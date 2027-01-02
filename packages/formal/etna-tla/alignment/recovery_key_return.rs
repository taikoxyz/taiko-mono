//! C must rejoin to decide H11. While it is stopped at H8, one landing
//! advances the checkpoint to its saved head or one block beyond it.
use super::*;
use lander::{
    batch::BatchBuilder,
    comet::{CometSource, HttpCometSource},
    l1::{LandingSource, RpcLandingSource},
};
use std::sync::Arc;

type Sample = [u64; 19];

// Prepare from the actual checkpoint, without any intervening C7 landing.
async fn jump(f: &ContractFixture, n: &ContractConsensus, end: u64, ab: &Set) -> Result<Pin> {
    let p = &f.anvil.provider;
    let comet = Arc::new(HttpCometSource::new(n.cmt.url(), Duration::from_secs(10))?);
    let source = Arc::new(RpcLandingSource::new(p.clone(), f.params.clone()));
    let cap = usize::try_from(end - 6)?;
    let builder = BatchBuilder::new(comet.clone(), source.clone(), cap);
    let snapshot = source.snapshot().await?;
    let tip = builder.tip(&snapshot).await?;
    ensure!(snapshot.checkpoint_height == 6 && tip == 10, "expected C6 and H10");
    let batch = builder.prepare(snapshot, tip, cap).await?.context("missing batch")?;
    let block = comet.block(end).await?;
    ensure!(
        batch.last_height() == end &&
            batch.input.lastBlockHash == block.execution.header.hash_slow() &&
            batch.input.lastCometHash == block.comet_hash,
        "wrong endpoint for 7..={end}"
    );
    f.expect_statement(batch.statement_hash).await?;
    let receipt = land(p, &batch).await?;
    mine_l1_blocks(p, 2).await?;
    let pin = finalized(f).await?;
    ensure!(
        receipt.status() &&
            receipt.block_number == Some(pin.0) &&
            receipt.block_hash == Some(pin.1) &&
            checkpoint_as(f, n, pin, ab).await? == end,
        "batch did not land at the finalized pin"
    );
    Ok(pin)
}

enum Stage {
    Before,
    Waiting,
    Open(u16),
    Returned(u64),
}

struct Return {
    depth: u64,
    end: u64,
    roles: Members,
    branch: l1::Branch,
    saved: Window,
}

impl Return {
    async fn sample(&self, f: &ContractFixture, g: &Generations, stage: Stage) -> Result<Sample> {
        let n = &g.current;
        let slot = self.roles.0[2];
        let ([head, settled, _, receipts], pin, _) = self.branch.sample(f).await?;
        let ab = self.roles.pair(f, 0, 1)?.validator_set();
        let landing = if matches!(stage, Stage::Before) {
            checkpoint(f, n, pin).await?
        } else {
            checkpoint_as(f, n, pin, &ab).await?
        };
        let returned = matches!(stage, Stage::Returned(_));
        let tip = n.cmt.latest_height().await?;
        ensure!(tip == if returned { self.end + 4 } else { 10 }, "unexpected tip {tip}");
        let live = Window::capture(g, tip)?;
        let active = n.cmt.signing_set(tip + 1).await?;
        let queued = &live.tip().next_validators;
        let h = if returned { 11 } else { 9 };
        let signing = if returned {
            Store::new(app_dir(n, 0)).load_at(9)?.context("H9 decision")?.next_validators
        } else {
            ab.clone()
        };
        // The certified block is H9 or H11 even when the current tip is H13.
        let mut voters = None;
        for i in 0..4 {
            if i == slot && !returned {
                continue;
            }
            let store = Store::new(app_dir(n, i));
            let (id, mask) = bootstrap::confirmed_as(f, n, i, h, &signing).await?;
            let bits = self.roles.mask(|j| mask & (1 << j) != 0);
            ensure!(
                id == store.load_at(h)?.context("confirmed app")?.last_comet_hash &&
                    bits == self.roles.members(f, &signing)? &&
                    voters.replace(bits).is_none_or(|old| old == bits) &&
                    store.load()?.as_ref() == Some(live.tip()) &&
                    store.load_at(tip - 1)?.context("selection")?.next_validators == active &&
                    n.peers[i].signing_set(tip + 1).await? == active,
                "peer {i} disagrees on H{h} or its current schedule"
            );
        }
        let window = if returned { &live } else { &self.saved };
        let (disk, files) = window.files(app_dir(n, slot))?;
        let [latest, _, _, held] = window.execution(n.formal_el(&f.l2, slot), &f.l2).await?;
        ensure!(files == 31 && held == 31 && latest == disk.last_height, "C app and EL history");
        let (phase, reply, route, status) = match stage {
            Stage::Before => (0, 0, 0, None),
            Stage::Waiting => (1, 0, 0, None),
            Stage::Open(port) => {
                let reply = info(port, std::slice::from_ref(&disk))?;
                let s = wait_until("C trust before launch", LIMIT, POLL, || async {
                    let s = catchup::read_status(port)?;
                    let seen = s
                        .trust_target
                        .as_ref()
                        .is_some_and(|t| t.height == landing && t.comet_hash.is_some());
                    let settled = s.trust_phase == TrustPhase::Ready ||
                        (s.trust_phase == TrustPhase::CatchingUp && landing > s.head);
                    Ok((seen && settled).then_some(s))
                })
                .await?;
                (2, reply, 0, Some(s))
            }
            Stage::Returned(route) => {
                let peer = &n.peers[slot];
                let id = peer.call("status", &[]).await?;
                ensure!(id["validator_info"]["address"] == f.keys[slot].address(), "C identity");
                (3, 0, route, Some(peer.abci_status().await?))
            }
        };
        let (target, matched) = if let Some(s) = status {
            let t = s.trust_target.context("missing landed target")?;
            let ready = s.trust_phase == TrustPhase::Ready;
            ensure!(
                s.head == disk.last_height &&
                    s.generation == 1 &&
                    s.last_checkpoint_height == disk.anchor.inbox.last_checkpoint_height &&
                    s.anchor == disk.anchor.number &&
                    s.signers == disk.signers &&
                    t.generation == 1 &&
                    t.inbox == f.inbox &&
                    (t.l1_number, t.l1_hash) == pin &&
                    t.height == landing &&
                    t.height == self.end &&
                    t.hash == n.cmt.envelope(landing).await?.block.header.hash_slow() &&
                    t.comet_hash ==
                        Some(bootstrap::confirmed_as(f, n, 0, landing, &ab).await?.0) &&
                    (if landing > s.head {
                        s.trust_phase == TrustPhase::CatchingUp
                    } else {
                        ready
                    }),
                "C trust or saved state at phase {phase}"
            );
            (t.height, if ready { t.height } else { 0 })
        } else {
            (0, 0)
        };
        Ok([
            self.depth,
            self.end,
            phase,
            head,
            settled,
            receipts,
            landing,
            tip,
            self.roles.members(f, &active)?,
            self.roles.members(f, queued)?,
            disk.last_height,
            disk.anchor.inbox.last_checkpoint_height,
            self.roles.members(f, &disk.next_validators)?,
            latest,
            reply,
            target,
            matched,
            route,
            voters.context("missing voters")?,
        ])
    }

    async fn run(self, f: &ContractFixture, g: &mut Generations) -> Result<[Sample; 4]> {
        let slot = self.roles.0[2];
        g.current.stop_node(slot).await;
        let signed = fs::read(g.current.signing_state_path(slot))?;
        let wal = g.current.comet_home(slot).join("data/cs.wal/wal");
        let prefix = fs::read(&wal)?;
        ensure!(!prefix.is_empty(), "empty WAL");
        for c in 5..=6 {
            advance(f, &g.current, c, Some(slot)).await?;
            bootstrap::depth_except(f, &g.current, c + 4, Some(slot)).await?;
            trust_at(&g.current, c + 4, Some(slot)).await?;
        }
        let nine = Store::new(app_dir(&g.current, 0)).load_at(9)?.context("online H9")?;
        let before = self.sample(f, g, Stage::Before).await?;
        let pin = jump(f, &g.current, self.end, &self.roles.pair(f, 0, 1)?.validator_set()).await?;
        waiting(f, &g.current, &self.roles, pin, self.end).await?;
        let paused = self.sample(f, g, Stage::Waiting).await?;
        let (port, _) = g.current.formal_open_app(slot, None, None, async |_, _| Ok(())).await?;
        let open = self.sample(f, g, Stage::Open(port)).await?;
        let n = &g.current;
        ensure!(
            finalized(f).await? == pin &&
                fs::read(n.signing_state_path(slot))? == signed &&
                fs::read(&wal)? == prefix &&
                n.formal_el(&f.l2, slot).engine()?.header_by_number(9).await?.is_none(),
            "C or the landing moved before launch"
        );
        let launch = Launch::start(n, slot).await?;
        let tip = self.end + 4;
        ready(f, n, tip).await?;
        wait_for_consensus(n, slot, tip).await?;
        ensure!(
            Store::new(app_dir(n, slot)).load_at(9)?.as_ref() == Some(&nine) &&
                n.peers[slot].signing_set(11).await? == nine.next_validators,
            "C caught up with a different H9 or H11 signing set"
        );
        for h in 9..=tip {
            ensure!(n.peers[slot].envelope(h).await? == n.cmt.envelope(h).await?, "different H{h}");
        }
        let live = self.sample(f, g, Stage::Returned(launch.route)).await?;
        self.branch.finish(f).await?;
        launch.verify()?;
        Ok([before, paused, open, live])
    }
}

async fn exercise(depth: u64, end: u64, slots: [usize; 4]) -> Result<()> {
    ensure!(depth <= 1 && matches!(end, 8 | 9) && slots[2] != 0, "key return inputs");
    let rows = with_recovery(async |f, g| {
        let roles = Members(slots);
        let (branch, _) = roles.prefix(f, &g.current, depth).await?;
        let saved = Window::capture(g, 8)?;
        Return { depth, end, roles, branch, saved }.run(f, g).await
    })
    .await?;
    let [a, b, c, d] = slots;
    println!("ETNA-ROSTER {a} {b} {c} {d}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! plan {
    ($name:ident, $depth:literal, $end:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            exercise($depth, $end, [0, 1, 2, 3]).await
        }
    };
}
plan!(equal_keep, 0, 8);
plan!(equal_replace_one, 1, 8);
plan!(ahead_keep, 0, 9);
plan!(ahead_replace_one, 1, 9);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [depth, end]: [u64; 2] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    exercise(depth, end, [3, 2, 1, 0]).await
}
