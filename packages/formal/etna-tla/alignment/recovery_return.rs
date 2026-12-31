//! Keep A's app at 8 while the other three validators follow L1.
//! Let A's Comet process return when the first landing height is final.
use super::*;
use alloy_eips::{
    BlockId,
    BlockNumberOrTag::{Finalized, Latest},
};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use catchup::{Launch, read_status, roles};
use lander::l1::{LandingSource, RpcLandingSource};
use serde_json::{Value, json};
use support::contracts::{IEtnaInbox, land};
use test_harness::{anvil_request, finalized_number, mine_l1_blocks};

type Row = [u64; 17];

struct Return {
    replace: bool,
    returning: usize,
    rows: Vec<Row>,
    base: u64,
    chain: Vec<B256>,
    original: Option<B256>,
    transaction: Option<B256>,
}

enum Phase<'a> {
    AppOnly(u16, &'a Window),
    Joined(&'a Launch),
    Swapped,
}

impl Return {
    // Normalize by the first finalized L1 height. Re-read the entire short
    // canonical prefix, including the parent of the one replaceable slot.
    async fn chain(&mut self, f: &ContractFixture) -> Result<[u64; 4]> {
        let p = &f.anvil.provider;
        let head = p.get_block_by_number(Latest).await?.context("L1 head")?.header;
        let pin = p.get_block_by_number(Finalized).await?.context("L1 finalized")?.header;
        let latest = head.number.checked_sub(self.base).context("head behind base")?;
        let finalized = pin.number.checked_sub(self.base).context("finality behind base")?;
        ensure!(
            latest <= 10 && finalized <= latest && latest + 1 >= self.chain.len() as u64,
            "L1 range"
        );
        let mut hashes = Vec::new();
        for offset in 0..=latest {
            let block =
                p.get_block_by_number((self.base + offset).into()).await?.context("L1 slot")?;
            let h = block.header;
            ensure!(
                h.number == self.base + offset &&
                    h.hash == h.inner.hash_slow() &&
                    hashes.last().is_none_or(|parent| *parent == h.parent_hash),
                "canonical L1 prefix"
            );
            if self.chain.get(offset as usize).is_some_and(|old| *old != h.hash) {
                ensure!(
                    self.replace &&
                        offset == 3 &&
                        latest == 3 &&
                        finalized < 3 &&
                        self.original == Some(self.chain[3]) &&
                        block.transactions.is_empty(),
                    "unexpected L1 replacement at {offset}"
                );
            }
            hashes.push(h.hash);
        }
        ensure!(
            hashes[latest as usize] == head.hash && hashes[finalized as usize] == pin.hash,
            "mixed L1 reads"
        );
        self.chain = hashes;
        let first = match self.original {
            None => 0,
            Some(hash) if self.chain.get(3) == Some(&hash) => 1,
            Some(_) => 2,
        };
        // At replacement the old receipt must disappear. On resubmission,
        // check the new canonical inclusion, even if the tx hash is reused.
        let receipt = if let Some(tx) = self.transaction {
            if let Some(r) = p.get_transaction_receipt(tx).await? {
                let slot = r
                    .block_number
                    .context("receipt height")?
                    .checked_sub(self.base)
                    .context("receipt before base")?;
                ensure!(
                    r.status() &&
                        r.transaction_hash == tx &&
                        slot <= latest &&
                        r.block_hash == Some(self.chain[slot as usize]),
                    "stale receipt"
                );
                slot
            } else {
                0
            }
        } else {
            0
        };
        Ok([latest, finalized, first, receipt])
    }

    async fn sample(
        &mut self,
        f: &ContractFixture,
        g: &Generations,
        phase: Phase<'_>,
    ) -> Result<()> {
        let nodes = &g.current;
        let i = self.returning;
        let p = &f.anvil.provider;
        let [latest, finalized, first, receipt] = self.chain(f).await?;
        let pending = RpcLandingSource::new(p.clone(), f.params.clone()).snapshot().await?;
        ensure!(
            pending.l1_block_hash == self.chain[latest as usize] &&
                pending.l1_block_number == self.base + latest &&
                pending.generation == 1 &&
                pending.checkpoint_hash ==
                    nodes
                        .cmt
                        .envelope(pending.checkpoint_height)
                        .await?
                        .block
                        .header
                        .hash_slow() &&
                pending.checkpoint_comet_hash ==
                    bootstrap::confirmed(f, nodes, 0, pending.checkpoint_height).await?.0,
            "latest landing"
        );
        let hash = self.chain[finalized as usize];
        let at = BlockId::hash_canonical(hash);
        let inbox = IEtnaInbox::new(f.inbox, p);
        let c = inbox.lastCheckpoint().block(at).call().await?;
        let checkpoint = c.height.to::<u64>();
        let record = inbox.landings(U256::from(checkpoint)).block(at).call().await?;
        ensure!(
            record.generation == 1 &&
                c.blockHash == record.elHash &&
                c.blockHash == nodes.cmt.envelope(checkpoint).await?.block.header.hash_slow() &&
                record.cometHash == bootstrap::confirmed(f, nodes, 0, checkpoint).await?.0,
            "finalized landing"
        );

        let away = match phase {
            Phase::AppOnly(..) => Some(i),
            Phase::Joined(_) => None,
            Phase::Swapped => Some(3 - i),
        };
        bootstrap::depth_except(f, nodes, checkpoint + 4, away).await?;
        trust_at(nodes, checkpoint + 4, away).await?;
        let tip = nodes.cmt.latest_height().await?;
        let (commit, mask) = bootstrap::confirmed(f, nodes, 0, tip - 1).await?;
        let (app, anchor, comet, route) = if let Phase::AppOnly(port, old) = phase {
            let (disk, files) = old.files(app_dir(nodes, i))?;
            let tags = old.execution(nodes.formal_el(&f.l2, i), &f.l2).await?;
            ensure!(files == 31 && tags == [8, 8, 4, 31], "returning app or EL changed");
            (info(port, &old.saved)?, disk.anchor.inbox.last_checkpoint_height, 0, 0)
        } else {
            let window = Window::capture(g, tip)?;
            let ([height, _, _], _) = window.online(f, nodes, i).await?;
            let (disk, files) = window.files(app_dir(nodes, i))?;
            let live = nodes.peers[i].call("status", &[]).await?;
            ensure!(
                files == 31 &&
                    live["validator_info"]["address"].as_str() ==
                        Some(f.keys[i].address().as_str()) &&
                    bootstrap::confirmed(f, nodes, i, tip - 1).await? == (commit, mask),
                "returned validator"
            );
            let route = if let Phase::Joined(launch) = phase { launch.route } else { 0 };
            (disk.last_height, disk.anchor.inbox.last_checkpoint_height, height, route)
        };

        // A may already be Ready for the same checkpoint at an older
        // finalized block. Require the worker to have observed this pin.
        let status = wait_until(
            "trust at frozen finalized L1",
            Duration::from_secs(30),
            Duration::from_millis(150),
            || async {
                let s = if let Phase::AppOnly(port, _) = phase {
                    read_status(port)?
                } else {
                    nodes.peers[i].abci_status().await?
                };
                let current = s.trust_target.as_ref().is_some_and(|t| {
                    t.l1_number == self.base + finalized && t.comet_hash.is_some()
                });
                Ok(current.then_some(s))
            },
        )
        .await?;
        let target = status.trust_target.context("trust target")?;
        ensure!(
            status.head == app &&
                status.generation == 1 &&
                status.last_checkpoint_height == anchor &&
                target.inbox == f.inbox &&
                target.generation == 1 &&
                target.l1_hash == hash &&
                target.hash == record.elHash &&
                target.comet_hash == Some(record.cometHash),
            "trust target at pin"
        );
        let trusted = match status.trust_phase {
            TrustPhase::Ready => target.height,
            TrustPhase::CatchingUp => 0,
            TrustPhase::Acquiring => anyhow::bail!("no checkpoint at frozen pin"),
        };
        self.rows.push([
            self.replace as u64,
            self.rows.len() as u64,
            latest,
            finalized,
            first,
            receipt,
            pending.checkpoint_height,
            checkpoint,
            tip,
            app,
            anchor,
            target.height,
            trusted,
            comet,
            route,
            tip - 1,
            roles(i, mask),
        ]);
        Ok(())
    }

    async fn observe(&mut self, f: &ContractFixture, g: &mut Generations) -> Result<()> {
        for c in 2..=4 {
            bootstrap::advance(f, &g.current, c).await?;
        }
        ready(f, &g.current, 8).await?;
        let old = Window::capture(g, 8)?;
        let i = self.returning;
        let other = 3 - i;
        g.current.stop_node(i).await;
        let frozen = fs::read(g.current.signing_state_path(i))?;
        for c in 5..=8 {
            bootstrap::advance_except(f, &g.current, c, Some(i)).await?;
        }
        trust_at(&g.current, 12, Some(i)).await?;
        let p = &f.anvil.provider;
        set_interval_mining(p, 0).await?;
        anvil_request::<Value>(p, "evm_setAutomine", json!([true])).await?;
        let batch = bootstrap::prepare(f, &g.current, 9, Some(i)).await?;
        let (port, _) = g.current.formal_open_app(i, None, None, async |_, _| Ok(())).await?;
        let offline = || Phase::AppOnly(port, &old);
        self.base = finalized_number(p).await?;
        self.sample(f, g, offline()).await?;
        let x = land(p, &batch).await?;
        self.original = Some(x.block_hash.context("first landing block")?);
        self.transaction = Some(x.transaction_hash);
        self.sample(f, g, offline()).await?;
        ensure!(self.chain.get(3) == self.original.as_ref(), "first inclusion");
        if self.replace {
            anvil_request::<Value>(p, "anvil_reorg", json!({"depth":1,"tx_block_pairs":[]}))
                .await?;
            self.sample(f, g, offline()).await?;
            ensure!(self.chain.get(3) != self.original.as_ref(), "unchanged L1 block");
            self.transaction = Some(land(p, &batch).await?.transaction_hash);
        } else {
            mine_l1_blocks(p, 1).await?;
        }
        self.sample(f, g, offline()).await?;
        mine_l1_blocks(p, 1).await?;
        self.sample(f, g, offline()).await?;
        ensure!(fs::read(g.current.signing_state_path(i))? == frozen, "A signed before launch");
        let launch = Launch::start(&g.current, i).await?;
        self.sample(f, g, Phase::Joined(&launch)).await?;
        g.current.stop_node(other).await;
        let stopped = fs::read(g.current.signing_state_path(other))?;
        mine_l1_blocks(p, 1).await?;
        self.sample(f, g, Phase::Swapped).await?;
        let next = bootstrap::prepare(f, &g.current, 10, Some(other)).await?;
        let r = land(p, &next).await?;
        mine_l1_blocks(p, 2).await?;
        self.sample(f, g, Phase::Swapped).await?;
        ensure!(r.status() && r.block_hash.as_ref() == self.chain.get(8), "successor landing");
        ensure!(
            fs::read(g.current.signing_state_path(other))? == stopped,
            "B signed after stopping"
        );
        launch.verify()
    }
}
async fn run(replace: bool, returning: usize) -> Result<()> {
    ensure!(matches!(returning, 1 | 2), "returning validator");
    let mut trial = Return {
        replace,
        returning,
        rows: Vec::new(),
        base: 0,
        chain: Vec::new(),
        original: None,
        transaction: None,
    };
    with_recovery(async |f, g| trial.observe(f, g).await).await?;
    println!("ETNA-ROLES {returning} {}", 3 - returning);
    println!("ETNA {}", serde_json::to_string(&trial.rows)?);
    Ok(())
}
#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_keep() -> Result<()> {
    run(false, 1).await
}
#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_replace() -> Result<()> {
    run(true, 2).await
}
#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [replace]: [u64; 1] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    match replace {
        0 => run(false, 2).await,
        1 => run(true, 1).await,
        _ => anyhow::bail!("unknown branch choice {replace}"),
    }
}
