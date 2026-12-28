//! Two real client binaries, one signing domain and a finalized L1 schedule change.

#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
#[path = "support/signer_progress.rs"]
mod signer_progress;
mod support {
    pub mod formal_commit;
    pub mod process;
    #[allow(dead_code)]
    pub mod recovery;
    pub mod validator_store;
}

use abci::{AppState, Store, app::trust::TrustPhase, l1::layout::inbox};
use alloy::{primitives::aliases::U48, sol_types::SolCall};
use alloy_eips::BlockId;
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use contracts_support::{
    ContractFixture,
    contracts::{IEtnaInbox, MAX_ANCHOR_AGE, transact},
};
use serde_json::{Value, json};
use signer_progress::Progress;
use std::{
    env, fs,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU8, Ordering},
};
use support::{
    formal_commit::check_commit,
    process::{Liveness, wait},
    recovery::{Commands, Installed},
    validator_store::app_dir,
};
use test_harness::{
    ContractConsensus, anvil_request, dev_signer, finalized_number, mine_l1_blocks,
};

// Each ignored test runs alone in a separate process. Only the ABCI CLI
// uses this hook. The stock launcher always owns the same Comet home.
static NEXT: AtomicU8 = AtomicU8::new(0);

fn binary(version: u8) -> PathBuf {
    match version {
        1 => Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/support/previous-client"),
        2 => PathBuf::from(env!("CARGO_BIN_EXE_taiko-client")),
        _ => panic!("unexpected client launch"),
    }
}

fn selected_client() -> PathBuf {
    binary(NEXT.swap(0, Ordering::SeqCst))
}

type Reading = [u64; 16];

#[derive(Clone, Copy)]
struct Plan {
    kind: u64,
    cancel: u64,
    late: u64,
    threshold: u64,
}

impl Plan {
    // Compare the whole word, including all reserved bits. Both builds support
    // ruleset 0 only. Cancelling ruleset 1 retains its number and moves its time.
    fn label(&self, word: U256) -> Result<u64> {
        let rules = |time| (U256::from(1) << 48) | (U256::from(time) << 96);
        let label = if word == rules(self.threshold) {
            1
        } else if word == U256::from(self.threshold) << 144 {
            2
        } else if word == rules(abci::UINT48_MAX) {
            3
        } else {
            ensure!(word == U256::ZERO, "unexpected Inbox slot 260 {word}");
            4
        };
        Ok(label)
    }

    async fn write(&self, f: &ContractFixture, cancel: bool) -> Result<()> {
        let time = U48::from(self.threshold);
        let input = if self.kind == 1 {
            IEtnaInbox::scheduleRulesCall {
                _expectedGeneration: U48::ZERO,
                _rules: U48::from(1),
                _time: if cancel { U48::MAX } else { time },
            }
            .abi_encode()
        } else {
            IEtnaInbox::scheduleStopCall {
                _expectedGeneration: U48::ZERO,
                _time: if cancel { U48::ZERO } else { time },
            }
            .abi_encode()
        };
        transact(&f.anvil.provider, dev_signer().address(), f.inbox, input).await?;
        Ok(())
    }
}

struct Run<'a> {
    f: &'a ContractFixture,
    c: &'a ContractConsensus,
    home: Installed,
    plan: Plan,
    cmd: Commands,
    rows: Vec<Reading>,
}

impl Run<'_> {
    fn store(&self) -> Store {
        Store::new(self.home.app.clone())
    }

    fn position(&self, disk: &AppState) -> Result<Progress> {
        signer_progress::sample(
            &self.c.signing_state_path(0),
            &self.home.home.join("data/cs.wal/validator-key"),
            &self.f.keys[0].address(),
            disk.last_height,
            disk.last_height,
        )
    }

    async fn slot(&self, height: u64) -> Result<U256> {
        Ok(self
            .f
            .anvil
            .provider
            .get_storage_at(self.f.inbox, U256::from(inbox::RULES_SCHEDULE))
            .block_id(BlockId::number(height))
            .await?)
    }

    async fn record(
        &mut self,
        build: u8,
        before: &AppState,
        observed: u64,
        after: &AppState,
        cause: u64,
        ready: bool,
        previous: &Progress,
    ) -> Result<()> {
        let target = finalized_number(&self.f.anvil.provider).await?;
        let word = self.slot(target).await?;
        let anchored = after.anchor.inbox.rules_schedule;
        ensure!(anchored == self.slot(after.anchor.number).await?, "wrong persisted schedule");
        ensure!(
            before.chain_id == self.c.chain_id &&
                after.chain_id == self.c.chain_id &&
                before.generation == 0 &&
                after.generation == 0 &&
                after.inbox == self.f.inbox &&
                after.max_anchor_age == MAX_ANCHOR_AGE,
            "changed deployment"
        );
        self.position(after)?.continues(previous)?;
        let event = self.rows.len() as u64 + 1;
        let p = self.plan;
        self.rows.push([
            p.kind,
            p.cancel,
            p.late,
            event,
            build.into(),
            p.label(word)?,
            p.label(anchored)?,
            after.anchor.number,
            target,
            before.last_height,
            observed,
            after.last_height,
            cause,
            ready.into(),
            1,
            self.home.app.join("fatal-evidence.txt").try_exists()?.into(),
        ]);
        Ok(())
    }

    // Check each newly committed height before folding a run into "two or more".
    // The boundary block must carry the new anchor, and later blocks inherit it.
    async fn chain(&self, before: &AppState, observed: u64, target: u64) -> Result<()> {
        let rpc = &self.c.cmt;
        let store = self.store();
        ensure!(store.load_at(before.last_height)?.as_ref() == Some(before), "lost prefix");
        let parent = rpc.call("block", &[("height", before.last_height.to_string())]).await?;
        let id: B256 = parent["block_id"]["hash"].as_str().context("retained ID")?.parse()?;
        ensure!(before.last_comet_hash == id, "Comet reopened a different head");
        let mut prev = before.clone();
        let l1 = self.f.anvil.provider.get_block_by_number(target.into()).await?.context("L1")?;
        for h in before.last_height + 1..=observed {
            let disk = store.load_at(h)?.context("committed state")?;
            let env = rpc.envelope(h).await?;
            let b = &env.block.header;
            let id = rpc.call("block", &[("height", h.to_string())]).await?;
            let comet: B256 = id["block_id"]["hash"].as_str().context("Comet ID")?.parse()?;
            let el = self.f.l2.provider.get_block_by_number(h.into()).await?.context("EL")?;
            ensure!(
                disk.last_height == h &&
                    disk.last_comet_hash == comet &&
                    disk.parent.hash == b.hash_slow() &&
                    disk.parent.hash == el.header.hash &&
                    b.number == h &&
                    b.parent_hash == prev.parent.hash &&
                    b.timestamp == disk.parent.timestamp &&
                    b.timestamp > prev.parent.timestamp,
                "different committed blocks at {h}"
            );
            ensure!(
                disk.anchor.number == target &&
                    disk.anchor.hash == l1.header.hash &&
                    env.anchor.is_some() == (prev.anchor.number != target) &&
                    disk.anchor.inbox.rules_schedule == self.slot(target).await? &&
                    (b.timestamp >= self.plan.threshold) == !self.rows.is_empty(),
                "schedule or anchor at {h}"
            );
            if h < observed {
                let set = rpc.signing_set(h).await?;
                ensure!(set == self.f.fallback_keys.validator_set(), "new signing domain");
                check_commit(h, &set, rpc.commit_signers(h).await?)?;
            }
            prev = disk;
        }
        Ok(())
    }

    // A live single validator can commit again while we read its earlier blocks.
    // Keep this gap out of the live count. Check every extra app state against the
    // EL after shutdown, then check Comet's retained tip at the next start.
    async fn stopped(&self, active: &AppState, end: &AppState) -> Result<()> {
        let mut prev = active.parent.hash;
        for h in active.last_height + 1..=end.last_height {
            let disk = self.store().load_at(h)?.context("shutdown history")?;
            let el =
                self.f.l2.provider.get_block_by_number(h.into()).await?.context("shutdown EL")?;
            ensure!(
                disk.last_height == h &&
                    disk.chain_id == active.chain_id &&
                    disk.generation == active.generation &&
                    disk.anchor == active.anchor &&
                    el.header.number == h &&
                    el.header.parent_hash == prev &&
                    el.header.timestamp == disk.parent.timestamp &&
                    (el.header.timestamp >= self.plan.threshold) == !self.rows.is_empty() &&
                    el.header.hash == disk.parent.hash,
                "different shutdown state at {h}"
            );
            prev = disk.parent.hash;
        }
        ensure!(prev == end.parent.hash, "shutdown tip");
        Ok(())
    }

    async fn session(&mut self, build: u8) -> Result<()> {
        let store = self.store();
        let before = store.load()?.context("stopped client")?;
        let previous = self.position(&before)?;
        let p = &self.f.anvil.provider;
        let target = finalized_number(p).await?;
        let header = p.get_block_by_number(target.into()).await?.context("L1 header")?;
        let rpc = &self.c.cmt;
        let name = format!("session-{}", self.rows.len());
        ensure!(NEXT.swap(build, Ordering::SeqCst) == 0, "pending launch");
        let mut pair = self.cmd.start_recovered(&self.home, &name).await?;
        ensure!(NEXT.load(Ordering::SeqCst) == 0, "missing ABCI process");
        let status = wait(&mut pair, "two commits or a schedule pause", 75, || async {
            let s = rpc.abci_status().await?;
            let Some(t) = &s.trust_target else { return Ok(None) };
            let loaded = rpc.call("status", &[]).await?;
            let has_key = loaded["validator_info"]["address"].as_str() ==
                Some(self.f.keys[0].address().as_str());
            let paused =
                matches!(s.halt_reason.as_deref(), Some("planned_stop" | "unsupported_ruleset"));
            Ok((s.generation == 0 &&
                t.l1_number == target &&
                t.l1_hash == header.header.hash &&
                t.inbox == self.f.inbox &&
                s.trust_phase == TrustPhase::Ready &&
                has_key &&
                rpc.latest_height().await? == s.head &&
                (paused || (s.head >= before.last_height + 2 && s.halt_reason.is_none())))
            .then_some(s))
        })
        .await?;
        let cause = match status.halt_reason.as_deref() {
            None => 0,
            Some("unsupported_ruleset") => 2,
            Some("planned_stop") => 3,
            _ => unreachable!(),
        };
        let active = store.load_at(status.head)?.context("missing status state")?;
        ensure!(active.anchor.number == status.anchor, "wrong status anchor");
        self.chain(&before, status.head, target).await?;
        pair.running()?;
        pair.stop().await?;
        let after = store.load()?.context("stopped client")?;
        ensure!(
            after.last_height >= status.head &&
                after.anchor == active.anchor &&
                (cause == 0 || after == active),
            "head changed during a pause"
        );
        self.stopped(&active, &after).await?;
        self.record(
            build,
            &before,
            status.head,
            &after,
            cause,
            status.trust_phase == TrustPhase::Ready,
            &previous,
        )
        .await
    }

    async fn run(&mut self) -> Result<()> {
        self.session(1).await?;
        let before = self.store().load()?.context("prior head")?;
        let position = self.position(&before)?;
        if self.plan.cancel == 1 {
            self.plan.write(self.f, true).await?;
        }
        let p = &self.f.anvil.provider;
        anvil_request::<Value>(p, "evm_setNextBlockTimestamp", json!([self.plan.threshold]))
            .await?;
        mine_l1_blocks(p, 4).await?;
        let tip = finalized_number(p).await?;
        let now = p.get_block_by_number(tip.into()).await?.context("advanced L1")?;
        ensure!(
            now.header.timestamp >= self.plan.threshold &&
                now.header.timestamp > before.anchor.timestamp + MAX_ANCHOR_AGE,
            "the old anchor must expire"
        );
        let offline = self.store().load()?.context("offline head")?;
        ensure!(offline == before, "offline anchor update");
        self.record(0, &before, before.last_height, &offline, 0, false, &position).await?;
        if self.plan.late == 1 {
            self.session(1).await?;
        }
        self.session(2).await
    }
}

async fn exercise([kind, cancel, late]: [u64; 3]) -> Result<()> {
    ensure!(env::current_dir()? == Path::new(env!("CARGO_MANIFEST_DIR")), "wrong staged build");
    ensure!((1..=2).contains(&kind) && cancel <= 1 && late <= 1, "unknown rollout");
    ensure!(fs::read(binary(1))? != fs::read(binary(2))?, "identical client binaries");
    test_harness::init_tracing();
    let f = ContractFixture::deploy().await?;
    let p = &f.anvil.provider;
    let head =
        p.get_block_by_number(p.get_block_number().await?.into()).await?.context("L1 head")?;
    let plan = Plan { kind, cancel, late, threshold: head.header.timestamp + MAX_ANCHOR_AGE + 600 };
    plan.write(&f, false).await?;
    mine_l1_blocks(p, 4).await?;
    // The fixture provides a committed domain. Stop it before opening that
    // same home with the previous binary. No key or state is reinitialized.
    let mut c = f.start_consensus().await?;
    c.wait_for_height(3).await?;
    c.stop_node(0).await;
    let mut cmd = Commands::new(&f, &c)?;
    cmd.lander = false;
    cmd.start_height = 0;
    let home = Installed { home: c.comet_home(0), app: app_dir(&c, 0) };
    let mut r = Run { f: &f, c: &c, home, plan, cmd, rows: Vec::new() };
    let result = r.run().await;
    if result.is_err() {
        r.cmd.diagnostics();
    }
    let rows = r.rows;
    c.stop().await?;
    result?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    exercise(serde_json::from_str(&env::var("ETNA_ROLLOUT")?)?).await
}

macro_rules! native {
    ($name:ident, $inputs:expr) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "docker"]
        async fn $name() -> Result<()> {
            exercise($inputs).await
        }
    };
}
native!(unknown, [1, 0, 1]);
native!(rules_cancelled, [1, 1, 0]);
native!(stop, [2, 0, 0]);
native!(stop_cancelled, [2, 1, 1]);
