//! Active consensus with one canonical L1 and different finalized reads.
#[path = "formal_view_branch.rs"]
mod branch;
#[path = "formal_view_replay.rs"]
mod replay;
#[path = "formal_view_votes.rs"]
mod votes;
use super::*;
use alloy_eips::{BlockId, BlockNumberOrTag::Finalized};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use catchup::{Launch, roles};
use serde_json::{Value, json};
use support::contracts::{IEtnaInbox, land};
use test_harness::{formal_view_rpc::View, mine_l1_blocks};

type Row = [u64; 20];
type Pin = (u64, B256);
const LIMIT: Duration = Duration::from_secs(45);
const POLL: Duration = Duration::from_millis(150);

// Read the real Inbox at the canonical block behind a local finalized tag.
// Validate both sides of the named checkpoint against actual Comet blocks.
async fn checkpoint(f: &ContractFixture, nodes: &ContractConsensus, pin: Pin) -> Result<u64> {
    checkpoint_as(f, nodes, pin, &f.fallback_keys.validator_set()).await
}

async fn checkpoint_as(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    pin: Pin,
    expected: &[(abci::key::ConsensusKey, u64)],
) -> Result<u64> {
    let p = &f.anvil.provider;
    let header = p.get_block_by_number(pin.0.into()).await?.context("canonical L1")?.header;
    ensure!(
        header.number == pin.0 && header.hash == pin.1 && header.inner.hash_slow() == pin.1,
        "changed finalized block"
    );
    let inbox = IEtnaInbox::new(f.inbox, p);
    let at = BlockId::hash_canonical(pin.1);
    let c = inbox.lastCheckpoint().block(at).call().await?;
    let h = c.height.to::<u64>();
    let record = inbox.landings(U256::from(h)).block(at).call().await?;
    ensure!(
        record.generation == 1 &&
            record.elHash == c.blockHash &&
            c.blockHash == nodes.cmt.envelope(h).await?.block.header.hash_slow() &&
            record.cometHash == bootstrap::confirmed_as(f, nodes, 0, h, expected).await?.0,
        "checkpoint {h}"
    );
    Ok(h)
}

async fn finalized(f: &ContractFixture) -> Result<Pin> {
    let header =
        f.anvil.provider.get_block_by_number(Finalized).await?.context("finalized")?.header;
    Ok((header.number, header.hash))
}

async fn advance(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    end: u64,
    away: Option<usize>,
) -> Result<Pin> {
    advance_as(f, nodes, end, away, &f.fallback_keys.validator_set()).await
}

async fn advance_as(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    end: u64,
    away: Option<usize>,
    expected: &[(abci::key::ConsensusKey, u64)],
) -> Result<Pin> {
    let p = &f.anvil.provider;
    let batch = bootstrap::prepare(f, nodes, end, away).await?;
    let receipt = land(p, &batch).await?;
    mine_l1_blocks(p, 2).await?;
    let pin = finalized(f).await?;
    ensure!(
        receipt.status() &&
            receipt.block_number == Some(pin.0) &&
            receipt.block_hash == Some(pin.1) &&
            checkpoint_as(f, nodes, pin, expected).await? == end,
        "landing {end} not at finalized tag"
    );
    Ok(pin)
}

async fn attach(
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
    i: usize,
    pin: Pin,
) -> Result<(View, Launch)> {
    nodes.stop_node(i).await;
    let view = View::start(f.anvil.http.clone(), pin).await?;
    let l1 = Some((view.url.clone(), f.params.clone()));
    nodes.formal_open_app(i, l1, None, async |_, _| Ok(())).await?;
    let start = Launch::start(nodes, i).await?;
    ready(f, nodes, 8).await?;
    Ok((view, start))
}

async fn target(nodes: &ContractConsensus, i: usize, pin: Pin, height: u64) -> Result<()> {
    wait_until("validator at expected L1 pin", LIMIT, POLL, || async {
        nodes.check_apps()?;
        let status = nodes.peers[i].abci_status().await?;
        Ok((status.trust_phase == TrustPhase::Ready &&
            status.trust_target.is_some_and(|t| {
                t.l1_number == pin.0 &&
                    t.l1_hash == pin.1 &&
                    t.height == height &&
                    t.generation == 1 &&
                    t.comet_hash.is_some()
            }))
        .then_some(()))
    })
    .await
}

async fn rounds(nodes: &ContractConsensus) -> Result<[u64; 4]> {
    let mut out = [0; 4];
    for (i, value) in out.iter_mut().enumerate() {
        let state = nodes.peers[i].call("consensus_state", &[]).await?;
        let hrs = state["round_state"]["height/round/step"].as_str().context("consensus state")?;
        let mut parts = hrs.split('/');
        ensure!(parts.next() == Some("9"), "expected consensus at 9 on {i}, read {hrs}");
        *value = parts.next().context("round")?.parse()?;
    }
    Ok(out)
}

// Bracket the window on all four validators. Any one can lag a quorum.
// The WALs must show a signed 2:2 split strictly inside all four intervals.
async fn blocked(nodes: &ContractConsensus, pin: Pin) -> Result<[[u64; 4]; 2]> {
    for i in [0, 3] {
        target(nodes, i, pin, 5).await?;
    }
    let first = rounds(nodes).await?;
    let lo = first.into_iter().max().context("first rounds")?;
    wait_until("live round with two validators behind", LIMIT, POLL, || async {
        nodes.check_apps()?;
        let last = rounds(nodes).await?;
        Ok(last.iter().all(|r| *r > lo + 4).then_some([first, last]))
    })
    .await
}

async fn stored(nodes: &ContractConsensus, i: usize) -> Result<u64> {
    let blocks = nodes.peers[i].call("blockchain", &[]).await?;
    let height = blocks["last_height"].as_str().context("block store height")?.parse::<u64>()?;
    let query = [("height", height.to_string())];
    let local = nodes.peers[i].call("block", &query).await?;
    let source = nodes.cmt.call("block", &query).await?;
    ensure!(
        local == source &&
            local["block"]["header"]["height"] == height.to_string() &&
            local["block"]["header"]["chain_id"] == nodes.chain_id,
        "stored Comet block at {height}"
    );
    Ok(height)
}

// In this four-peer fixture two validators at their local limits
// leave only two votes for the next block. A lone blocked application
// does not imply that consensus is waiting.
fn waiting_for_quorum(tip: u64, checkpoint: u64, a: u64, b: u64) -> bool {
    tip < checkpoint + 4 && tip == a + 4 && tip == b + 4
}

#[test]
fn observed_wait() {
    assert!(!waiting_for_quorum(8, 4, 4, 4)); // No new finalized checkpoint.
    assert!(waiting_for_quorum(8, 5, 4, 4));
    assert!(!waiting_for_quorum(8, 5, 4, 5)); // B has caught up.
    assert!(!waiting_for_quorum(8, 5, 5, 4));
    assert!(!waiting_for_quorum(9, 5, 4, 5)); // Only A's application is waiting.
    assert!(!waiting_for_quorum(11, 7, 7, 0)); // B has left.
}

enum Stage {
    Live,
    EarlierB(Pin),
    Open { end: u64, port: u16 },
    Replaying(u64),
    WithoutB,
}

struct Run {
    laggers: u64,
    staged: u64,
    interrupt: u64,
    a: usize,
    launch: Launch,
    view: View,
    windows: BTreeMap<u64, Window>,
    rows: Vec<Row>,
    ballots: votes::Ballots,
}

impl Run {
    async fn sample(
        &mut self,
        f: &ContractFixture,
        g: &Generations,
        pin: Pin,
        stage: Stage,
    ) -> Result<()> {
        let row = self.measure(f, g, pin, stage).await?;
        self.rows.push(row);
        Ok(())
    }

    async fn measure(
        &mut self,
        f: &ContractFixture,
        g: &Generations,
        pin: Pin,
        stage: Stage,
    ) -> Result<Row> {
        let n = &g.current;
        let i = self.a;
        let b = 3 - i;
        let real = finalized(f).await?;
        let c = checkpoint(f, n, real).await?;
        let view_a = checkpoint(f, n, pin).await?;
        let stopped = matches!(stage, Stage::WithoutB);
        let head = n.cmt.latest_height().await?;
        let local = view_a + 4;
        let held = local < head;
        let want = if held { local + 1 } else { head };
        let (phase, end, port) = match stage {
            Stage::Open { end, port } => (1, Some(end), Some(port)),
            Stage::Replaying(end) => (2, Some(end), None),
            _ => (0, None, None),
        };
        if end.is_some() {
            ensure!(held && head == 10, "expected pending replay at 10");
        } else {
            wait_until("A stores the next decision", LIMIT, POLL, || async {
                n.check_apps()?;
                Ok((stored(n, i).await? == want).then_some(()))
            })
            .await?;
        }
        if held && port.is_none() {
            // Comet saves a decided block before the app finishes applying it.
            // A second probe of the same older L1 header distinguishes a
            // continued wait from sampling once between save and apply.
            let start = self.view.counts(pin).await?;
            wait_until("A rechecks its L1 header", LIMIT, POLL, || async {
                n.check_apps()?;
                let (tags, headers) = self.view.counts(pin).await?;
                Ok((tags >= start.0 + 2 && headers >= start.1 + 2).then_some(()))
            })
            .await?;
        } else if !held {
            target(n, i, pin, view_a).await?;
        }
        let view_b = if stopped {
            0
        } else {
            let seen = if let Stage::EarlierB(older) = stage { older } else { real };
            let value = checkpoint(f, n, seen).await?;
            target(n, b, seen, value).await?;
            value
        };
        let b_app = Store::new(app_dir(n, b)).load()?.context("B store")?.last_height;
        let stalled = waiting_for_quorum(head, c, view_a, view_b);
        if stalled {
            // All four consensus reactors must still be at height 9.
            rounds(n).await?;
        }
        // C prunes as it advances. Capture its window before the next
        // landing so that a slower A can still be checked in full.
        self.windows.insert(head, Window::capture(g, head)?);
        let window = self.windows.get(&local).context("missing reference window")?;
        let (disk, files) = window.files(app_dir(n, i))?;
        let reply = if let Some(port) = port {
            let reply = info(port, &window.saved)?;
            let status = wait_until("trust before replay", LIMIT, POLL, || async {
                let s = catchup::read_status(port)?;
                Ok((s.trust_phase == TrustPhase::Ready).then_some(s))
            })
            .await?;
            let t = status.trust_target.context("missing reopened trust target")?;
            ensure!(
                reply == disk.last_height &&
                    status.head == reply &&
                    status.generation == 1 &&
                    status.anchor == disk.anchor.number &&
                    status.signers == disk.signers &&
                    status.last_checkpoint_height == view_a &&
                    t.generation == 1 &&
                    t.height == view_a &&
                    t.inbox == f.inbox &&
                    (t.l1_number, t.l1_hash) == pin &&
                    t.hash == n.cmt.envelope(view_a).await?.block.header.hash_slow() &&
                    t.comet_hash == Some(bootstrap::confirmed(f, n, 0, view_a).await?.0),
                "reopened state at {reply}"
            );
            reply
        } else {
            0
        };
        ensure!(self.view.counts(pin).await?.0 > 0, "unused A view");
        let [latest, safe, finalized, retained] =
            window.execution(n.formal_el(&f.l2, i), &f.l2).await?;
        let store = match end {
            Some(h) => h,
            None => stored(n, i).await?,
        };
        ensure!(
            files == 31 &&
                retained == 31 &&
                disk == *window.tip() &&
                store == want &&
                head == n.cmt.latest_height().await?,
            "inconsistent sample at {head}"
        );
        if !held {
            window.online(f, n, i).await?;
        }
        self.ballots.record(f, n, i, head).await?;
        if head == 10 {
            self.ballots.confirm(f, n, i, 9).await?;
        }
        let (confirmed, voters) = if stopped {
            (head - 1, self.ballots.confirm(f, n, i, head - 1).await?)
        } else {
            (0, 0)
        };
        n.check_apps()?;
        Ok([
            self.laggers,
            self.staged,
            self.interrupt,
            self.rows.len() as u64,
            phase,
            c,
            view_a,
            view_b,
            head,
            store,
            disk.last_height,
            disk.anchor.inbox.last_checkpoint_height,
            latest,
            safe,
            finalized,
            b_app,
            stalled as u64,
            confirmed,
            voters,
            reply,
        ])
    }

    async fn restart(
        &mut self,
        f: &ContractFixture,
        g: &mut Generations,
        pin: Pin,
    ) -> Result<replay::Replay> {
        let i = self.a;
        let signing = g.current.signing_state_path(i);
        let before = fs::read(&signing)?;
        g.current.formal_interrupt(i).await;
        self.launch.verify()?;
        let wal = g.current.comet_home(i).join("data/cs.wal/wal");
        let prefix = fs::read(&wal)?;
        let (end, _) = self.ballots.wal(f, &g.current, i)?;
        ensure!(end == 9, "missing durable decision at 9");
        let (port, _) = g.current.formal_open_app(i, None, None, async |_, _| Ok(())).await?;
        self.sample(f, g, pin, Stage::Open { end, port }).await?;
        let replay = replay::Replay::new(&g.current, i, &self.windows[&8], &self.windows[&9])?;
        self.launch = Launch::start(&g.current, i).await?;
        ensure!(self.launch.route == 1, "expected direct validator launch");
        wait_until("real Comet replay", LIMIT, POLL, || async {
            g.current.check_apps()?;
            Ok(replay.reached(false)?.then_some(()))
        })
        .await?;
        self.sample(f, g, pin, Stage::Replaying(end)).await?;
        ensure!(
            replay.reached(false)? &&
                fs::read(signing)? == before &&
                fs::read(&wal)?.starts_with(&prefix),
            "changed decision while awaiting L1"
        );
        Ok(replay)
    }

    async fn nine(
        &mut self,
        f: &ContractFixture,
        g: &Generations,
        base: Pin,
        five: Pin,
    ) -> Result<()> {
        for peer in [0, 3 - self.a, 3] {
            target(&g.current, peer, five, 5).await?;
        }
        bootstrap::depth_except(f, &g.current, 9, Some(self.a)).await?;
        self.sample(f, g, base, Stage::Live).await
    }

    async fn follow(
        &mut self,
        f: &ContractFixture,
        g: &mut Generations,
        base: Pin,
        path: Landing,
    ) -> Result<()> {
        let a = self.a;
        let b = 3 - a;
        let second =
            if self.laggers == 2 { Some(attach(f, &mut g.current, b, base).await?) } else { None };
        self.sample(f, g, base, Stage::Live).await?;
        let five = advance(f, &g.current, 5, None).await?;
        let split = second.is_some() && matches!(path, Landing::AtFirstSlot);
        if let Some((view, _)) = &second {
            if split {
                for peer in [0, 3] {
                    target(&g.current, peer, five, 5).await?;
                }
            } else {
                self.ballots.wait = Some(blocked(&g.current, five).await?);
            }
            self.sample(f, g, base, Stage::EarlierB(base)).await?;
            if !split {
                view.advance(five).await?;
            }
        }
        if !split {
            self.nine(f, g, base, five).await?;
        }
        let (partial, six) = match path {
            Landing::Direct => {
                let end = advance(f, &g.current, 6, Some(a)).await?;
                if let Some((view, _)) = &second {
                    view.advance(end).await?;
                }
                (if self.staged == 1 { five } else { end }, end)
            }
            Landing::AtFirstSlot => {
                branch::six(self, f, g, base, second.as_ref().map(|(view, _)| view)).await?
            }
        };
        bootstrap::depth_except(f, &g.current, 10, Some(a)).await?;
        trust_at(&g.current, 10, Some(a)).await?;
        self.sample(f, g, base, Stage::Live).await?;
        let replay = if self.interrupt == 1 { Some(self.restart(f, g, base).await?) } else { None };
        if partial != six {
            self.view.advance(partial).await?;
            self.sample(f, g, partial, Stage::Live).await?;
        }
        self.view.advance(six).await?;
        ready(f, &g.current, 10).await?;
        self.sample(f, g, six, Stage::Live).await?;
        if let Some(replay) = replay {
            ensure!(replay.reached(true)?, "replay failed to complete");
        }
        g.current.stop_node(b).await;
        if let Some((view, launch)) = second {
            ensure!(view.counts(six).await?.0 > 0, "unused B view");
            launch.verify()?;
        }
        let frozen = fs::read(g.current.signing_state_path(b))?;
        for h in 7..=8 {
            let pin = advance(f, &g.current, h, Some(b)).await?;
            self.view.advance(pin).await?;
            bootstrap::depth_except(f, &g.current, h + 4, Some(b)).await?;
            trust_at(&g.current, h + 4, Some(b)).await?;
            self.sample(f, g, pin, Stage::WithoutB).await?;
        }
        ensure!(fs::read(g.current.signing_state_path(b))? == frozen, "B signed after stopping");
        Ok(())
    }
}

enum Landing {
    Direct,
    AtFirstSlot,
}

async fn run(laggers: u64, staged: u64, interrupt: u64, a: usize, path: Landing) -> Result<()> {
    ensure!(
        matches!(laggers, 1 | 2) && staged <= 1 && interrupt <= 1 && matches!(a, 1 | 2),
        "view inputs"
    );
    let (rows, evidence) = with_recovery(async |f, g| {
        for h in 2..=4 {
            bootstrap::advance(f, &g.current, h).await?;
        }
        ready(f, &g.current, 8).await?;
        returned::controlled_mining(f).await?;
        let base = finalized(f).await?;
        let (view, start) = attach(f, &mut g.current, a, base).await?;
        let mut trial = Run {
            laggers,
            staged,
            interrupt,
            a,
            launch: start,
            view,
            windows: BTreeMap::new(),
            rows: Vec::new(),
            ballots: votes::Ballots::new(None),
        };
        trial.follow(f, g, base, path).await?;
        returned::check_span(f, base).await?;
        trial.launch.verify()?;
        let evidence = trial.ballots.report(f, &mut g.current, 3 - a).await?;
        Ok((trial.rows, evidence))
    })
    .await?;
    println!("ETNA-ROLES {a} {}", 3 - a);
    println!("ETNA-BALLOTS {evidence}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! schedule {
    ($name:ident, $count:literal, $staged:literal, $interrupt:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            run($count, $staged, $interrupt, $count, Landing::Direct).await
        }
    };
}

schedule!(one_jump, 1, 0, 0);
schedule!(one_staged, 1, 1, 0);
schedule!(two_jump, 2, 0, 0);
schedule!(two_staged, 2, 1, 0);
schedule!(restart_one_jump, 1, 0, 1);
schedule!(restart_one_staged, 1, 1, 1);
schedule!(restart_two_jump, 2, 0, 1);
schedule!(restart_two_staged, 2, 1, 1);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [laggers, staged, interrupt]: [u64; 3] =
        serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    ensure!(matches!(laggers, 1 | 2), "unknown delay");
    run(laggers, staged, interrupt, 3 - laggers as usize, Landing::Direct).await
}
