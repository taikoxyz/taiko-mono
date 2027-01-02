//! Three peers advance L1 while a fourth waits for its execution client.
//! After it rejoins, stop a different validator and inspect the commit
//! carried by the successor of the first block with the new quorum.
use super::*;
use abci::app::Status;
use alloy_primitives::B256;

type CatchupRow = [u64; 18];

// Read only complete launcher messages appended since this restart. A
// successful status request alone can still be served by a follower.
fn launch_route(log: &[u8]) -> Result<Option<u64>> {
    const FOLLOW: &str = "the node runs without the validator key";
    const RESTART: &str = "restarting with the validator key";
    const SIGN: &str = "the node starts with the validator key";
    let mut events = Vec::new();
    for line in log.split_inclusive(|b| *b == b'\n').filter(|l| l.ends_with(b"\n")) {
        let Some((_, text)) =
            std::str::from_utf8(line)?.strip_prefix("I[").and_then(|s| s.split_once("] "))
        else {
            continue;
        };
        let Some((message, fields)) = text.split_once(" module=main") else { continue };
        if !fields.starts_with(char::is_whitespace) {
            continue;
        }
        match message.trim_end() {
            FOLLOW => {
                ensure!(
                    fields.trim() == r#"reason="the app does not trust the chain yet""#,
                    "unexpected follower reason"
                );
                events.push(FOLLOW);
            }
            RESTART => events.push(RESTART),
            SIGN => events.push(SIGN),
            _ => {}
        }
    }
    match events.as_slice() {
        [] | [FOLLOW] | [FOLLOW, RESTART] => Ok(None),
        [SIGN] => Ok(Some(1)),
        [FOLLOW, RESTART, SIGN] => Ok(Some(2)),
        _ => anyhow::bail!("unexpected launch order {events:?}"),
    }
}

fn observed_route(path: &std::path::Path, offset: usize) -> Result<Option<u64>> {
    launch_route(fs::read(path)?.get(offset..).context("launcher log shrank")?)
}

pub(super) struct Launch {
    path: PathBuf,
    offset: usize,
    pub route: u64,
}

impl Launch {
    pub async fn start(nodes: &ContractConsensus, i: usize) -> Result<Self> {
        let path = nodes.comet_home(i).with_extension("log");
        let offset = fs::metadata(&path)?.len().try_into()?;
        nodes.formal_start_comet(i)?;
        let route = wait_until(
            "validator launch",
            Duration::from_secs(60),
            Duration::from_millis(150),
            || async { observed_route(&path, offset) },
        )
        .await?;
        Ok(Self { path, offset, route })
    }

    pub fn verify(&self) -> Result<()> {
        ensure!(
            observed_route(&self.path, self.offset)? == Some(self.route),
            "launcher route changed"
        );
        Ok(())
    }
}

#[test]
fn launch_order() -> Result<()> {
    let follow = "I[0] the node runs without the validator key   module=main reason=\"the app does not trust the chain yet\"\n";
    let restart = "I[1] restarting with the validator key   module=main\n";
    let sign = "I[2] the node starts with the validator key  module=main \n";
    assert_eq!(launch_route(sign.as_bytes())?, Some(1));
    assert_eq!(launch_route([follow, restart, sign].concat().as_bytes())?, Some(2));
    assert_eq!(launch_route([follow, restart, sign.trim_end()].concat().as_bytes())?, None);
    assert_eq!(launch_route(sign.replace("module=main", "module=other").as_bytes())?, None);
    assert_eq!(launch_route(sign.replace("module=main", "module=main2").as_bytes())?, None);
    for log in [
        [follow, sign].concat(),
        [sign, sign].concat(),
        [restart, sign].concat(),
        follow.replace("trust the chain", "have matching stores"),
    ] {
        assert!(launch_route(log.as_bytes()).is_err());
    }
    Ok(())
}

// The Comet RPC is down at this point. Read the app's own /status query
// over the same ABCI port as Info. Validate the entire response, including
// the protobuf envelope, success code and height, before using its JSON.
pub(super) fn read_status(port: u16) -> Result<Status> {
    let request = b"\x0b\x32\x09\x12\x07/status";
    ensure!(
        matches!(Request::decode(&request[1..])?, Request::Query(q) if q.path==b"/status"),
        "status request"
    );
    let bytes = exchange(port, request)?;
    let begin = bytes.windows(2).position(|w| w == b"{\"").context("missing status value")?;
    let end = bytes.iter().rposition(|b| *b == b'}').context("malformed status value")?;
    let value = bytes.get(begin..=end).context("empty status")?;
    let status = serde_json::from_slice::<Status>(value)?;
    let expected = Response::Query(response::Query {
        value: value.to_vec().into(),
        height: status.head.try_into()?,
        ..Default::default()
    })
    .encode();
    ensure!(bytes == expected, "query framing or height");
    Ok(status)
}

enum Stage {
    Live,
    Rejoined(u64),
    Rebooted,
    Waiting(u64),
    Open(u16),
}

// Isolate Reth's interpretation of a zero safe hash. Feed the actual
// network blocks to a separate EL. These controlled forkchoice calls
// cannot identify when the live application refreshed its trust.
async fn forkchoice_control(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    prefix: &[ExecutionBlock; 3],
    matched_after: u64,
) -> Result<()> {
    let node = replica(f, prefix).await?;
    let check = async {
        let engine = node.engine()?;
        let mut safe13 = 0;
        for h in 4..=14 {
            let block = nodes.cmt.envelope(h).await?.block;
            let hash = block.header.hash_slow();
            let safe = if h > matched_after { hash } else { B256::ZERO };
            let checkpoint = if h > 8 {
                nodes.cmt.envelope(h - 4).await?.block.header.hash_slow()
            } else {
                B256::ZERO
            };
            ensure!(
                engine.new_payload(&block).await? == PayloadVerdict::Valid,
                "control payload {h}"
            );
            ensure!(
                engine.forkchoice(hash, safe, checkpoint).await? == PayloadVerdict::Valid,
                "control forkchoice {h}"
            );
            let tags = el::tags(&node).await?;
            let expected_safe = if h > matched_after { hash } else { prefix[2].header.hash_slow() };
            let expected_final = if h > 8 { checkpoint } else { prefix[0].header.hash_slow() };
            ensure!(
                tags.map(|(_, hash)| hash) == [hash, expected_safe, expected_final],
                "unexpected control tags at {h} after match at {matched_after}"
            );
            if h == 13 {
                safe13 = tags[1].0;
            } else if h == 14 {
                println!("ETNA-FCU {matched_after} {safe13} {}", tags[1].0);
            }
        }
        Ok::<_, anyhow::Error>(())
    }
    .await;
    let stop = node.stop().await;
    check?;
    stop?;
    Ok(())
}

struct Catchup {
    release: u64,
    returning: usize,
    rows: Vec<CatchupRow>,
}

// Normalize verified physical signer bits into A (returning), B
// (second to stop), and the two continuously running peers.
pub(super) fn roles(returning: usize, mask: u8) -> u64 {
    let order = [returning, 3 - returning, 0, 3];
    order.into_iter().enumerate().fold(0, |out, (bit, i)| out | (u64::from((mask >> i) & 1) << bit))
}

impl Catchup {
    fn other(&self) -> usize {
        3 - self.returning
    }

    async fn record(
        &mut self,
        f: &ContractFixture,
        nodes: &ContractConsensus,
        window: &Window,
        stage: Stage,
    ) -> Result<()> {
        let i = self.returning;
        let tip = nodes.cmt.latest_height().await?;
        let (landing, hash) = f.checkpoint().await?;
        // At C9 the checkpoint can be ahead of every file on the returning
        // peer. Use the uninterrupted peer as an independent reference.
        ensure!(
            hash == nodes.cmt.envelope(landing).await?.block.header.hash_slow(),
            "different landed hash"
        );
        let (disk, files) = window.files(app_dir(nodes, i))?;
        ensure!(files == 31, "returning app lost a retained file");
        let route = if let Stage::Rejoined(route) = stage { route } else { 0 };
        let (waited, reply, target, trusted, comet) = match stage {
            Stage::Live | Stage::Rejoined(_) => {
                let ([h, c, _], _) = window.online(f, nodes, i).await?;
                let identity = nodes.peers[i].call("status", &[]).await?;
                ensure!(
                    identity["validator_info"]["address"].as_str() ==
                        Some(f.keys[i].address().as_str()),
                    "unexpected live validator identity at {h}"
                );
                (0, 0, c, c, h)
            }
            Stage::Rebooted => (0, 0, 0, 0, 0),
            Stage::Waiting(target) => (target, 0, 0, 0, 0),
            Stage::Open(port) => {
                let reply = info(port, &window.saved)?;
                let status = wait_until(
                    "app trust before Comet",
                    Duration::from_secs(30),
                    Duration::from_millis(150),
                    || async {
                        let s = read_status(port)?;
                        let seen = s
                            .trust_target
                            .as_ref()
                            .is_some_and(|t| t.height == landing && t.comet_hash.is_some());
                        let resolved = s.trust_phase == TrustPhase::Ready ||
                            (s.trust_phase == TrustPhase::CatchingUp && landing > s.head);
                        Ok((seen && resolved).then_some(s))
                    },
                )
                .await?;
                let target = status.trust_target.context("no pre-Comet trust target")?;
                ensure!(
                    status.head == reply &&
                        status.generation == 1 &&
                        status.anchor == disk.anchor.number &&
                        status.signers == disk.signers &&
                        status.last_checkpoint_height ==
                            disk.anchor.inbox.last_checkpoint_height &&
                        target.generation == 1 &&
                        target.inbox == f.inbox &&
                        target.height == landing &&
                        target.hash == hash &&
                        target.comet_hash ==
                            Some(bootstrap::confirmed(f, nodes, 0, landing).await?.0),
                    "pre-Comet status disagrees with the saved head or landed hashes"
                );
                let trusted =
                    if status.trust_phase == TrustPhase::Ready { target.height } else { 0 };
                (0, reply, target.height, trusted, 0)
            }
        };
        // In particular, sample the tags after the trust reply and before
        // launching Comet. A read during startup could see an older view.
        let [latest, safe, finalized, held] =
            window.execution(nodes.formal_el(&f.l2, i), &f.l2).await?;
        // H9 is the first block committed while A is stopped. Read its
        // canonical commit only once H10 exists. Peer zero never stops.
        let (confirmed, voters) = if tip >= 10 {
            let (block, mask) = bootstrap::confirmed(f, nodes, 0, tip - 1).await?;
            if comet != 0 {
                ensure!(
                    bootstrap::confirmed(f, nodes, i, tip - 1).await? == (block, mask),
                    "different commits"
                );
            }
            (tip - 1, roles(i, mask))
        } else {
            (0, 0)
        };
        self.rows.push([
            self.release,
            self.rows.len() as u64,
            tip,
            landing,
            disk.last_height,
            disk.anchor.inbox.last_checkpoint_height,
            latest,
            safe,
            finalized,
            held,
            waited,
            reply,
            target,
            trusted,
            comet,
            route,
            confirmed,
            voters,
        ]);
        Ok(())
    }

    async fn observe(&mut self, f: &ContractFixture, g: &mut Generations) -> Result<()> {
        for c in 2..=4 {
            bootstrap::advance(f, &g.current, c).await?;
        }
        ready(f, &g.current, 8).await?;
        let old = Window::capture(g, 8)?;
        let nodes = &mut g.current;
        self.record(f, nodes, &old, Stage::Live).await?;
        let i = self.returning;
        let other = self.other();
        let prefix = [
            g.prefix.clone(),
            nodes.cmt.envelope(2).await?.block,
            nodes.cmt.envelope(3).await?.block,
        ];
        nodes.stop_node(i).await;
        let frozen = fs::read(nodes.signing_state_path(i))?;
        nodes.formal_set_el(i, replica(f, &prefix).await?).await?;
        el::restart(nodes.formal_el(&f.l2, i)).await?;
        self.record(f, nodes, &old, Stage::Rebooted).await?;

        // The waiting app and donor have no network connection until
        // these landings and their corresponding successors are visible.
        let release = self.release;
        let (port, _) = nodes
            .formal_open_app(
                i,
                Some((f.anvil.http.clone(), f.params.clone())),
                Some(&f.l2),
                async |active, observed| {
                    for c in 5..=release {
                        bootstrap::advance_except(f, active, c, Some(i)).await?;
                        trust_at(active, c + 4, Some(i)).await?;
                        self.record(f, active, &old, Stage::Waiting(observed)).await?;
                    }
                    Ok(())
                },
            )
            .await?;
        self.record(f, nodes, &old, Stage::Open(port)).await?;
        ensure!(
            fs::read(nodes.signing_state_path(i))? == frozen,
            "signing state changed before rejoin"
        );
        let launch = Launch::start(nodes, i).await?;
        ready(f, nodes, release + 4).await?;
        let restored = Window::capture(g, release + 4)?;
        self.record(f, &g.current, &restored, Stage::Rejoined(launch.route)).await?;

        g.current.stop_node(other).await;
        let stopped = fs::read(g.current.signing_state_path(other))?;
        for c in release + 1..=release + 2 {
            bootstrap::advance_except(f, &g.current, c, Some(other)).await?;
            trust_at(&g.current, c + 4, Some(other)).await?;
            let window = Window::capture(g, c + 4)?;
            self.record(f, &g.current, &window, Stage::Live).await?;
        }
        ensure!(fs::read(g.current.signing_state_path(other))? == stopped, "stopped peer signed");
        launch.verify()?;
        if release == 9 {
            for h in [9, 13] {
                forkchoice_control(f, &g.current, &prefix, h).await?;
            }
        }
        Ok(())
    }
}

async fn run(release: u64, returning: usize) -> Result<()> {
    ensure!(
        matches!(release, 5 | 6 | 8 | 9) && matches!(returning, 1 | 2),
        "invalid catch-up inputs"
    );
    let mut trace = Catchup { release, returning, rows: Vec::new() };
    with_recovery(async |f, g| trace.observe(f, g).await).await?;
    println!("ETNA-ROLES {returning} {}", trace.other());
    println!("ETNA {}", serde_json::to_string(&trace.rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_one() -> Result<()> {
    run(5, 2).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_two() -> Result<()> {
    run(6, 1).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_at_head() -> Result<()> {
    run(8, 2).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_beyond_head() -> Result<()> {
    run(9, 1).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [release]: [u64; 1] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    match release {
        5 => run(5, 1).await,
        6 => run(6, 2).await,
        8 => run(8, 1).await,
        9 => run(9, 2).await,
        _ => anyhow::bail!("unknown release checkpoint {release}"),
    }
}
