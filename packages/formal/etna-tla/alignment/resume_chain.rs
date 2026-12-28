//! Verify the ABCI pruning floor and Comet history after two new landings.
use super::*;
use crate::support::process::wait;
use abci::app::trust::TrustPhase;
use std::{env, path::Path};

type Observation = [u64; 12];
const LIMIT: u64 = 4;

struct Run<'a> {
    f: &'a ContractFixture,
    c: &'a ContractConsensus,
    full: &'a FullNode,
    home: Installed,
    key: [u64; 3],
    root: TrustRoot,
    rows: Vec<Observation>,
}

impl Run<'_> {
    fn store(&self) -> Store {
        Store::new(self.home.app.clone())
    }

    fn disk(&self) -> Result<AppState> {
        let state = self.store().load()?.context("no retained state")?;
        ensure!(
            state.generation == 0 &&
                state.chain_id == self.c.chain_id &&
                state.trust_root == Some(self.root),
            "wrong chain, generation or persisted bootstrap root"
        );
        Ok(state)
    }

    fn offered(&self) -> Result<u64> {
        let file = published(&self.home)?;
        ensure!(file.is_none() || file == Some(self.root), "different bootstrap file");
        Ok(file.map_or(0, |r| r.trust_height))
    }

    async fn landings(&self, included: u64, finalized: u64) -> Result<()> {
        for (tag, height) in [(Latest, included), (Finalized, finalized)] {
            checkpoint_at(self.f, tag, (height, el_hash(&self.f.l2, height).await?)).await?;
        }
        Ok(())
    }

    /// Check the saved state while offline. At launch the file is sampled
    /// after publishing, but the app height is from immediately before opening.
    async fn offline(
        &mut self,
        event: u64,
        saved: &AppState,
        included: u64,
        finalized: u64,
    ) -> Result<()> {
        let [s, gap, late] = self.key;
        self.landings(included, finalized).await?;
        if event != 4 {
            ensure!(self.disk()? == *saved, "offline state changed");
        }
        self.rows.push([
            s,
            gap,
            late,
            event,
            saved.last_height,
            included,
            finalized,
            0,
            0,
            saved.retained_floor(),
            self.root.trust_height,
            self.offered()?,
        ]);
        Ok(())
    }

    /// At a pressure hold no further commits are possible until L1 advances.
    /// ABCI prunes below the adopted checkpoint. Comet keeps every block
    /// after the original base, including those below that checkpoint.
    async fn retained(&self, state: &AppState, first: u64) -> Result<u64> {
        let store = self.store();
        let rpc = &self.full.comet;
        let floor = state.retained_floor();
        ensure!(first == self.root.height + 1 && first <= floor, "incorrect Comet base");
        for h in 0..=state.last_height {
            let saved = store.load_at(h)?;
            ensure!(saved.is_some() == (h >= floor), "unexpected ABCI retention at {h}");
            if h < first {
                continue;
            }
            let el = el_hash(&self.full.el, h).await?;
            let id = block_id(rpc, h).await?;
            let header = rpc.envelope(h).await?.block.header;
            let block = rpc.call("block", &[("height", h.to_string())]).await?;
            let app_hash: B256 =
                block["block"]["header"]["app_hash"].as_str().context("Comet app hash")?.parse()?;
            ensure!(
                header.number == h &&
                    header.hash_slow() == el &&
                    header.parent_hash == app_hash &&
                    header.parent_hash == el_hash(&self.full.el, h - 1).await? &&
                    el == el_hash(&self.f.l2, h).await? &&
                    id == block_id(&self.c.cmt, h).await?,
                "inconsistent retained history at {h}"
            );
            if let Some(local) = saved {
                ensure!(
                    local.last_height == h &&
                        local.parent.hash == el &&
                        local.last_comet_hash == id &&
                        local.trust_root == Some(self.root),
                    "inconsistent stored block at {h}"
                );
            }
        }
        Ok(floor)
    }

    async fn hold(
        &mut self,
        node: &mut RecoveredNode,
        event: u64,
        included: u64,
        target: u64,
    ) -> Result<u64> {
        let [s, gap, late] = self.key;
        let rpc = &self.full.comet;
        let head = target + LIMIT;
        wait_committed(rpc, head, node).await?;
        let status = wait(node, "the finalized checkpoint match", 90, || async {
            let status = rpc.abci_status().await?;
            let ready = status.trust_phase == TrustPhase::Ready &&
                status.trust_target.as_ref().is_some_and(|r| r.height == target);
            Ok(ready.then_some(status))
        })
        .await?;
        let matched = status.trust_target.context("no ready target")?;
        check_pin(self.f, &matched).await?;
        self.landings(included, target).await?;
        let info = rpc.call("status", &[]).await?;
        let earliest = info["sync_info"]["earliest_block_height"]
            .as_str()
            .context("earliest Comet block")?
            .parse()?;
        let disk = self.disk()?;
        ensure!(
            info["node_info"]["network"] == self.c.chain_id &&
                info["validator_info"]["voting_power"] == "0" &&
                status.generation == 0 &&
                status.head == head &&
                disk.last_height == head &&
                rpc.latest_height().await? == head &&
                matched.hash == el_hash(&self.full.el, target).await? &&
                matched.comet_hash == Some(block_id(rpc, target).await?),
            "inconsistent full node at {head}"
        );
        let floor = self.retained(&disk, earliest).await?;
        // Read all committed hashes up to the current hold. Project the two
        // resumed heights once, before any late release of L1 finality.
        let (name, first) = if event == 1 { ("join", earliest) } else { ("resume", s + LIMIT + 1) };
        let log =
            fs::read_to_string(self.full.commands.dir.path().join(format!("{name}-app.log")))?;
        for (h, id) in terminal(&log, first, head)? {
            ensure!(id == el_hash(&self.full.el, h).await?, "wrong committed block at {h}");
            if (event == 6 || (event == 8 && late == 0)) && h <= first + 1 {
                self.rows.push([s, gap, late, 5, h, included, target, 0, 0, 0, 0, 0]);
            }
        }
        self.rows.push([
            s,
            gap,
            late,
            event,
            disk.last_height,
            included,
            target,
            matched.height,
            earliest,
            floor,
            self.root.trust_height,
            self.offered()?,
        ]);
        Ok(matched.l1_number)
    }

    async fn release(&mut self, tip: u64, inclusion: (u64, B256)) -> Result<()> {
        let [s, gap, late] = self.key;
        let p = &self.f.anvil.provider;
        mine_l1_blocks(p, 3).await?;
        let new = (tip, el_hash(&self.f.l2, tip).await?);
        ensure!(
            checkpoint_at(self.f, Finalized, new).await?.0 >= inclusion.0 &&
                checkpoint_at(self.f, inclusion.0.into(), new).await? == inclusion,
            "finality did not cover the same inclusion"
        );
        self.landings(tip, tip).await?;
        self.rows.push([s, gap, late, 7, 0, tip, tip, 0, 0, 0, 0, 0]);
        set_interval_mining(p, 1).await
    }

    async fn resume(mut self, mut node: RecoveredNode) -> Result<Vec<Observation>> {
        let [s, gap, late] = self.key;
        let (f, c, full) = (self.f, self.c, self.full);
        let p = &f.anvil.provider;
        let genesis = self.home.genesis()?;
        let first_pin = self.hold(&mut node, 1, s, s).await?;
        node.stop().await?;
        let saved = self.disk()?;
        let stopped = s + LIMIT;
        ensure!(saved.last_height == stopped, "stop outside the first hold");
        let middle = stopped - gap;
        let tip = stopped + 2;
        land(f, c, s, middle).await?;
        mine_l1_blocks(p, 3).await?;
        self.offline(2, &saved, middle, middle).await?;
        c.wait_for_height(middle + LIMIT).await?;

        // Freeze the finalized L1 view at the intermediate landing.
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
        land(f, c, middle, tip).await?;
        let inclusion = checkpoint_at(f, Latest, (tip, el_hash(&f.l2, tip).await?)).await?;
        self.offline(3, &saved, tip, middle).await?;
        if late == 0 {
            self.release(tip, inclusion).await?;
        }

        full.el.restart().await?;
        ensure!(self.disk()? == saved, "restart lost the stopped app");
        let mut again = full.commands.start_recovered(&self.home, "resume").await?;
        ensure!(self.home.genesis()? == genesis, "changed genesis");
        self.offline(4, &saved, tip, if late == 1 { middle } else { tip }).await?;
        let mut prior_pin = first_pin;
        if late == 1 {
            prior_pin = self.hold(&mut again, 6, tip, middle).await?;
            ensure!(first_pin < prior_pin && prior_pin < inclusion.0, "wrong intermediate pin");
            self.release(tip, inclusion).await?;
        }
        let final_pin = self.hold(&mut again, 8, tip, tip).await?;
        ensure!(prior_pin < final_pin && inclusion.0 <= final_pin, "stale pin after finality");
        again.stop().await?;
        ensure!(self.disk()?.last_height == tip + LIMIT, "lost resumed head");
        Ok(self.rows)
    }
}

async fn scenario(
    f: &ContractFixture,
    c: &ContractConsensus,
    key @ [s, _, _]: [u64; 3],
) -> Result<()> {
    // At s=4 there is no successor. The landing reads both peers' histories.
    wait_until(
        "the first pressure limit",
        Duration::from_secs(90),
        Duration::from_millis(100),
        || async {
            c.check_apps()?;
            for peer in &c.peers {
                if peer.latest_height().await? != LIMIT || peer.abci_status().await?.head != LIMIT {
                    return Ok(None);
                }
            }
            Ok(Some(()))
        },
    )
    .await?;
    land(f, c, 0, s).await?;
    mine_l1_blocks(&f.anvil.provider, 3).await?;
    c.wait_for_height(s + LIMIT).await?;
    let mut blocks = vec![];
    for h in 1..=s {
        blocks.push(c.cmt.envelope(h).await?.block);
    }
    let mut full = FullNode::prepare(f, c, &blocks).await?;
    full.commands.start_height = 0;
    let result = async {
        let home = full.commands.fresh_stores("full")?;
        let node = full.commands.start_recovered(&home, "join").await?;
        let root = published(&home)?.context("full node did not publish the imported root")?;
        ensure!(
            root.height + 2 == s &&
                root.trust_height == s &&
                root.app_hash == el_hash(&full.el, root.height).await? &&
                root.trust_hash == block_id(&c.cmt, s).await?,
            "wrong imported root"
        );
        let rows = Run { f, c, full: &full, home, key, root, rows: vec![] }.resume(node).await?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
        Ok(())
    }
    .await;
    full.finish(result).await
}

async fn verify(key: [u64; 3]) -> Result<()> {
    ensure!(env::current_dir()? == Path::new(env!("CARGO_MANIFEST_DIR")), "wrong staged client");
    ensure!(matches!(key, [3, 1, 0..=1] | [4, 0, 0..=1]), "unexpected inputs");
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(4, LIMIT).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let c = f.start_consensus().await?;
    let result = scenario(&f, &c, key).await;
    c.stop().await?;
    result
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    verify(serde_json::from_str(&env::var("ETNA_JOIN")?)?).await
}

macro_rules! native {
    ($name:ident, $input:expr) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "docker"]
        async fn $name() -> Result<()> {
            verify($input).await
        }
    };
}

native!(below_early, [3, 1, 0]);
native!(below_late, [3, 1, 1]);
native!(at_head_early, [4, 0, 0]);
native!(at_head_late, [4, 0, 1]);
