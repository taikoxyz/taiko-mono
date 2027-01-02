//! A recovery store sees an older finalized height on a second node of the same L1.
use super::*;
use std::{future::poll_fn, pin::pin, task::Poll};

type Case = [u64; 6];
type Link = Arc<Mutex<Geth>>;
const WRITES: [(u64, u64); 8] = [(1, 3), (2, 1), (4, 3), (6, 1), (6, 3), (10, 2), (12, 2), (12, 3)];
const STEPS: [&str; 4] = ["select", "finalizeFirst", "finalizeSecond", "finalize"];

fn advance(link: &Link, actions: &[&str]) -> Result<()> {
    let mut geth = link.lock().unwrap();
    ensure!(geth.calls.is_empty());
    for action in actions {
        ensure!(geth.exchange(&json!(action))? == true, "failed to {action}");
    }
    Ok(())
}

fn pins(fork: &Branches) -> impl Iterator<Item = &Block> {
    std::iter::once(&fork.parent).chain(&fork.a).chain(&fork.b)
}

fn view(fork: &Branches, depth: u64) -> &Block {
    if depth == 0 { &fork.parent } else { &fork.b[depth as usize - 1] }
}

// Each attempt to resume an existing store proves one own_anchor. Other
// operations, e.g. installing a new home, can read additional records.
fn reads(link: &Link, at: &Block, resume: bool) -> Result<()> {
    let mut geth = link.lock().unwrap();
    ensure!(read(&geth, at)? == 1);
    if resume {
        let mut proofs = geth.calls.iter().filter(|(req, _)| req["method"] == "eth_getProof");
        let (proof, _) = proofs.next().context("missing startup anchor")?;
        ensure!(
            proof["params"][1] == json!(crate::l1::layout::inbox::anchor_slots()) &&
                proof["params"][2] == json!(format!("0x{:x}", at.pin.height)) &&
                proofs.next().is_none()
        );
    }
    geth.calls.clear();
    Ok(())
}

async fn follow(main: &Link, other: &Link, [p, a, plan, r, l, f]: Case) -> Result<()> {
    ensure!(a == 9 && WRITES.contains(&(plan, r)) && l < r && (f == r || f == 3));
    let chain = Chain::load(main, [p, a, plan, 0])?;
    let peer = Chain::load(other, [p, a, plan, 0])?;
    let fork = &chain.fork;
    ensure!(fork.inbox == peer.fork.inbox);
    for (x, y) in pins(fork).zip(pins(&peer.fork)) {
        ensure!(x.pin == y.pin && x.generation == y.generation && x.fallback == y.fallback);
    }
    advance(main, &STEPS[..=r as usize])?;
    advance(other, &STEPS[..=l as usize])?;
    let at = view(fork, r);
    ensure!(at.generation == view(fork, r - 1).generation + 1);
    let dir = tempfile::tempdir()?;
    let live = Store::new(dir.path().join("live"));
    let cold = Store::new(dir.path().join("cold"));
    let mut node = chain.install(&live, at).await?;
    reads(main, at, false)?;
    drop(chain.install(&cold, at).await?);
    reads(main, at, false)?;
    let saved = live.load()?.context("missing installed state")?;
    let original = published(&live)?;
    let g = saved.generation;
    let cut = saved.start_height();

    // Both children remain on B. Change the RPC endpoint between calls,
    // before the first live refresh, without lowering either finalized head.
    std::mem::swap(&mut *main.lock().unwrap(), &mut *other.lock().unwrap());
    let engine = MockEngine::with_chain(chain.headers[..=cut as usize].iter().cloned());
    let mut opening = pin!(App::open(
        chain.rpc.clone(),
        engine,
        chain.params.clone(),
        cold.clone(),
        AppOptions::default()
    ));
    let mut rows = Vec::new();
    let start = Instant::now();
    for (event, ms, depth) in [(1, 0, l), (2, 100, l), (3, 300, f)] {
        if event == 3 {
            advance(main, &STEPS[l as usize + 1..=f as usize])?;
        }
        let block = view(fork, depth);
        // The in-process transport replies synchronously. Keep the same
        // startup future pinned through both sleeps and skip spurious wakes.
        let attempt = timeout(
            Duration::from_millis(301),
            poll_fn(|cx| {
                let result = opening.as_mut().poll(cx);
                if result.is_pending() && main.lock().unwrap().calls.is_empty() {
                    Poll::Pending
                } else {
                    Poll::Ready(result)
                }
            }),
        )
        .await?;
        ensure!(start.elapsed() == Duration::from_millis(ms), "wrong startup time at {event}");
        reads(main, block, true)?;
        let refresh = node.refresh_trust().await;
        reads(main, block, false)?;
        let status = node.status().context("missing live status")?;
        ensure!(node.state() == Some(&saved) && status.head == cut && status.generation == g);
        let evidence = live.fatal_evidence()?;
        let (warm, marker, offline) = match (attempt, refresh) {
            (Poll::Pending, Ok(())) => {
                let reason = format!(
                    "own finalized L1 {} precedes the recovery block {}; waiting",
                    block.pin.height, at.pin.height
                );
                ensure!(
                    event < 3 &&
                        evidence.is_none() &&
                        status.trust_phase == TrustPhase::Acquiring &&
                        status.trust_target.is_none() &&
                        status.trust_reason.as_deref().is_some_and(|s| s.ends_with(&reason))
                );
                (0, 0, 0)
            }
            (Poll::Ready(Ok(mut resumed)), Ok(())) => {
                ensure!(
                    event == 3 && evidence.is_none() && status.trust_phase == TrustPhase::Ready
                );
                check_target(&status, block, fork.inbox)?;
                resumed.align_startup().await?;
                ensure!(
                    resumed.state() == Some(&saved) &&
                        resumed
                            .status()
                            .is_some_and(|s| s.trust_target.is_none() &&
                                s.trust_phase == TrustPhase::Acquiring)
                );
                resumed.refresh_trust().await?;
                reads(main, block, false)?;
                ensure!(resumed.status().as_ref() == Some(&status));
                (1, 0, 1)
            }
            (
                Poll::Ready(Err(StartError::Refused(reason))),
                Err(err @ AbciError::SafetyHalt(_)),
            ) => {
                let record = evidence.context("halt not persisted")?;
                let generation = record
                    .strip_prefix(&format!("safety halt: generation {g} superseded by "))
                    .and_then(|s| s.split_once(" on own finalized L1: "))
                    .context("wrong halt reason")?
                    .0
                    .parse::<u64>()?;
                let superseded = format!(
                    "generation {g}, which generation {generation} superseded on own finalized L1"
                );
                ensure!(
                    event == 3 &&
                        record == err.to_string() &&
                        generation > g &&
                        generation == block.generation &&
                        status.trust_target.is_none() &&
                        reason.contains(&superseded)
                );
                (3, generation, 3)
            }
            _ => bail!("unexpected recovery outcome at attempt {event}"),
        };
        let publication = cold.start_dir().try_exists()?;
        ensure!(publication == (offline == 1) && cold.fatal_evidence()?.is_none());
        if publication {
            ensure!(published(&cold)? == original && published(&live)? == original);
        }
        for store in [&live, &cold] {
            ensure!(
                store.load()?.as_ref() == Some(&saved) &&
                    store.load_original_genesis()?.as_ref() == Some(&original)
            );
        }
        ensure!(start.elapsed() == Duration::from_millis(ms));
        let target = status.trust_target.map_or(0, |t| t.l1_number - fork.parent.pin.height);
        rows.push([
            p,
            a,
            plan,
            r,
            l,
            f,
            event,
            g,
            cut,
            block.pin.height - fork.parent.pin.height,
            block.generation,
            warm,
            target,
            marker,
            offline,
            u64::from(publication),
        ]);
    }
    advance(main, &STEPS[f as usize + 1..])?;
    advance(other, &STEPS[r as usize + 1..])?;
    println!("ETNA {}", json!(rows));
    Ok(())
}

async fn replay(inputs: Vec<Case>) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let start = || Geth::start_test("TestRecoveryRPC").map(|g| Arc::new(Mutex::new(g)));
    let (main, other) = (start()?, start()?);
    for input in inputs {
        follow(&main, &other, input).await.with_context(|| format!("recovery lag {input:?}"))?;
    }
    for link in [main, other] {
        link.lock().unwrap().finish()?;
    }
    Ok(())
}

#[tokio::test(start_paused = true)]
#[ignore = "requires two private geth instances"]
async fn native() -> Result<()> {
    let mut inputs = Vec::new();
    for p in [0, 2] {
        for (plan, r) in WRITES {
            for l in 0..r {
                for f in r..=3 {
                    if (f == r || f == 3) && (p / 2 + plan + r + l + f) % 2 == 1 {
                        inputs.push([p, 9, plan, r, l, f]);
                    }
                }
            }
        }
    }
    replay(inputs).await
}

#[tokio::test(start_paused = true)]
#[ignore = "requires ETNA_RECOVERY_LAG and two private geth instances"]
async fn driven() -> Result<()> {
    replay(serde_json::from_str(&std::env::var("ETNA_RECOVERY_LAG")?)?).await
}
