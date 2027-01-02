//! Switch one live validator from an Unzen EL head, land its first Etna
//! range and restart on either side of that landing's L1 finality.
use std::{env, fs, time::Duration};

use abci::{RpcL1Source, app::trust::TrustPhase, genesis::GenesisError, rules};
use alloy::sol_types::SolCall;
use alloy_eips::BlockNumberOrTag;
use alloy_primitives::{B256, U256, aliases::U48};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::comet::{CometSource, HttpCometSource};
use test_harness::{ContractConsensus, anvil_request, mine_l1_blocks, wait_until};

use super::{ContractFixture, GENESIS_SETTER, IEtnaInbox, MockUnzenInbox, forward, transact};
use crate::{
    join_landing::{check_pin_at, submit},
    support::contracts::view,
};

alloy::sol! {
    function proposeCutoff() external view returns (uint48);
}

#[path = "unzen_el.rs"]
mod unzen_el;

struct Trace<'a> {
    f: &'a ContractFixture,
    inputs: [u64; 3],
    preconfirmation: Option<B256>,
    // Preserve the decided endpoint across the first landing and restart.
    endpoint: Option<(B256, B256)>,
    stopped_at: Option<u64>,
    rows: Vec<[u64; 17]>,
}

impl Trace<'_> {
    // The first Etna vote is canonical only once the successor carries it.
    async fn first_commit(&self, nodes: &ContractConsensus) -> Result<u64> {
        let start = &self.f.parent_header;
        let h = start.number + 1;
        let cmt = &nodes.cmt;
        let first = cmt.envelope(h).await?.block.header;
        let fork = self.f.params.switch.as_ref().context("switch")?.fork_timestamp;
        ensure!(
            first.number == h && first.timestamp >= fork && first.parent_hash == start.hash_slow()
        );
        rules::check_fixed_fields(&first)?;
        let extra = rules::decode_extra_data(&first.extra_data)?;
        ensure!(extra.generation == 0 && extra.miss_bitmap == 0);
        let anchor = self
            .f
            .anvil
            .provider
            .get_block_by_number(extra.anchor.into())
            .await?
            .context("first anchor")?;
        ensure!(first.parent_beacon_block_root == Some(anchor.header.state_root));
        let el =
            self.f.l2.provider.get_block_by_number(h.into()).await?.context("first Etna block")?;
        ensure!(el.header.inner == first && el.header.hash == first.hash_slow());
        ensure!(cmt.header_app_hash(h).await? == start.hash_slow());
        ensure!(cmt.header_app_hash(h + 1).await? == el.header.hash);

        let commit = cmt.call("commit", &[("height", h.to_string())]).await?;
        let next = cmt.call("block", &[("height", (h + 1).to_string())]).await?;
        let last = &next["block"]["last_commit"];
        ensure!(commit["canonical"] == true && last == &commit["signed_header"]["commit"]);
        ensure!(cmt.commit_signers(h).await? == [self.f.keys[0].address()]);
        Ok(last["height"].as_str().context("commit height")?.parse()?)
    }

    async fn running(&mut self, nodes: &ContractConsensus, finalized: u64) -> Result<[u64; 6]> {
        let f = self.f;
        let tip = finalized + f.params.unsettled_limit;
        nodes.wait_for_height(tip).await?;
        let (status, locked) = wait_until(
            "Etna pressure after switch",
            Duration::from_secs(90),
            Duration::from_millis(100),
            || async {
                nodes.check_apps()?;
                let status = nodes.cmt.abci_status().await?;
                let locked =
                    f.l2.provider
                        .get_block_by_number(BlockNumberOrTag::Finalized)
                        .await?
                        .context("EL finality")?
                        .header;
                Ok((status.head == tip &&
                    nodes.cmt.latest_height().await? == tip &&
                    f.l2.provider.get_block_number().await? == tip &&
                    status.halt_reason.as_deref() == Some("back_pressure") &&
                    status.trust_phase == TrustPhase::Ready &&
                    status.last_checkpoint_height == finalized &&
                    status.trust_target.as_ref().is_some_and(|t| t.height == finalized) &&
                    locked.number == finalized)
                    .then_some((status, locked)))
            },
        )
        .await?;
        let target = status.trust_target.context("missing ready target")?;
        ensure!(target.generation == 0 && status.generation == 0 && locked.hash == target.hash);
        check_pin_at(f, &target, self.inputs[0]).await?;
        let source = HttpCometSource::new(nodes.cmt.url(), Duration::from_secs(10))?;
        let endpoint = self.inputs[0] + 2;
        let mut saved = None;
        for h in endpoint..=tip {
            let decided = source.block(h).await?;
            let header = decided.execution.header;
            let block = f.l2.provider.get_block_by_number(h.into()).await?.context("Etna block")?;
            ensure!(header == block.header.inner && header.hash_slow() == block.header.hash);
            ensure!(header.parent_hash == nodes.cmt.header_app_hash(h).await?);
            if h == endpoint {
                saved = Some((block.header.hash, decided.comet_hash));
                if finalized == endpoint {
                    ensure!(
                        target.hash == block.header.hash &&
                            target.comet_hash == Some(decided.comet_hash)
                    );
                }
            }
        }
        ensure!(
            saved.is_some() && (self.endpoint.is_none() || self.endpoint == saved),
            "decided endpoint changed"
        );
        self.endpoint = saved;
        Ok([
            status.head,
            status.last_checkpoint_height,
            target.height,
            locked.number,
            self.first_commit(nodes).await?,
            u64::from(self.stopped_at.is_some_and(|pin| target.l1_number > pin)),
        ])
    }

    async fn sample(&mut self, event: u64, nodes: Option<&ContractConsensus>) -> Result<()> {
        let f = self.f;
        let [s, stale, early] = self.inputs;
        let p = &f.anvil.provider;
        let inbox = IEtnaInbox::new(f.inbox, p);
        let (included, hash) = f.checkpoint().await?;
        let safe = inbox.lastCheckpoint().block(BlockNumberOrTag::Finalized.into()).call().await?;
        let finalized = safe.height.to::<u64>();
        let initial = match abci::build_genesis(&RpcL1Source::new(p.clone()), &f.params).await {
            Err(GenesisError::StartNotWritten) if event <= 2 => 0,
            result => {
                let doc = result?;
                ensure!(event > 2 && doc.app_hash.parse::<B256>()? == f.parent_header.hash_slow());
                ensure!(doc.initial_height == (s + 1).to_string());
                if let Some(c) = nodes {
                    ensure!(c.chain_id == doc.chain_id);
                }
                doc.initial_height.parse()?
            }
        };
        let [head, anchor, trusted, el_final, confirmed, renewed] = match nodes {
            Some(c) => self.running(c, finalized).await?,
            None => [0; 6],
        };
        let el = f.l2.provider.get_block_number().await?;
        let old = if let Some(pre) = self.preconfirmation {
            let block =
                f.l2.provider
                    .get_block_by_number((s + 1).into())
                    .await?
                    .context("height above S")?;
            u64::from(block.header.hash == pre)
        } else {
            0
        };
        unzen_el::check_start(f).await?;
        let start = f.parent_header.hash_slow();
        if included != 0 {
            let original = inbox.landings(U256::from(s)).call().await?;
            ensure!(
                original.parentHeight == U48::from(s) &&
                    original.generation.is_zero() &&
                    original.elHash == start &&
                    original.cometHash.is_zero(),
                "lost switch start"
            );
        }
        let record = inbox.landings(U256::from(included)).call().await?;
        ensure!(record.generation.is_zero() && record.elHash == hash);
        if included > s {
            ensure!(
                included == s + 2 &&
                    record.parentHeight == U48::from(s) &&
                    !record.cometHash.is_zero()
            );
            ensure!(self.endpoint == Some((hash, record.cometHash)), "landed another decision");
        }
        ensure!(
            safe.blockHash ==
                if finalized == 0 {
                    B256::ZERO
                } else if finalized == s {
                    start
                } else {
                    hash
                }
        );
        self.rows.push([
            s,
            stale,
            early,
            event,
            included,
            finalized,
            initial,
            el,
            old,
            head,
            anchor,
            trusted,
            el_final,
            confirmed,
            record.parentHeight.to(),
            u64::from(!record.cometHash.is_zero()),
            renewed,
        ]);
        Ok(())
    }

    async fn active(&mut self, c: &mut ContractConsensus) -> Result<()> {
        let [s, _, early] = self.inputs;
        self.sample(4, Some(c)).await?;
        submit(self.f, c, s, s + 2).await?;
        self.sample(5, Some(c)).await?;
        c.stop_node(0).await;
        let state = c.signing_state_path(0);
        let bytes = fs::read(&state)?;
        let p = &self.f.anvil.provider;
        // Even a restart before landing finality must use a newer L1
        // block. The old match has the same L2 height and EL hash.
        let pin = test_harness::finalized_number(p).await?;
        self.stopped_at = Some(pin);
        mine_l1_blocks(p, if early == 1 { 1 } else { 4 }).await?;
        ensure!(test_harness::finalized_number(p).await? > pin);
        self.sample(6, None).await?;
        ensure!(fs::read(&state)? == bytes, "offline signer changed");
        let block = self
            .f
            .l2
            .provider
            .get_block_by_number(BlockNumberOrTag::Latest)
            .await?
            .context("offline head")?;
        ensure!(self.endpoint.context("endpoint")?.0 == block.header.hash);
        c.restart_node(0).await?;
        if early == 1 {
            self.sample(7, Some(c)).await?;
            mine_l1_blocks(p, 4).await?;
        }
        self.sample(8, Some(c)).await
    }
}

async fn observe(f: &mut ContractFixture, inputs: [u64; 3]) -> Result<Vec<[u64; 17]>> {
    let [s, stale, _] = inputs;
    let config = f.params.switch.clone().context("switch")?;
    let (t, unzen) = (config.fork_timestamp, config.unzen_inbox);
    // SWITCH section 1. Both Inboxes, the ABCI client and the EL
    // use the same scheduled timestamp, set before the last Unzen block.
    let p = &f.anvil.provider;
    let scheduled = transact(
        p,
        f.admin,
        unzen,
        MockUnzenInbox::setProposeCutoffCall { _cutoff: U48::from(t) }.abi_encode(),
    )
    .await?;
    let block = p
        .get_block_by_hash(scheduled.block_hash.context("schedule block")?)
        .await?
        .context("missing schedule")?;
    ensure!(block.header.timestamp < t, "late scheduling transaction");
    ensure!(view(p, unzen, proposeCutoffCall {}).await? == U48::from(t));
    ensure!(view(p, f.inbox, IEtnaInbox::etnaForkTimeCall {}).await? == U48::from(t));
    for h in 1..=s {
        f.parent_header = unzen_el::extend(f, t, h).await?;
    }
    let preconfirmation =
        if stale == 1 { Some(unzen_el::extend(f, t, s + 1).await?.hash_slow()) } else { None };
    let hash = f.parent_header.hash_slow();
    let receipt = forward(f, unzen, (s, hash, f.parent_header.state_root)).await?;
    ensure!(receipt.status());
    anvil_request::<serde_json::Value>(p, "evm_setNextBlockTimestamp", serde_json::json!([t]))
        .await?;
    mine_l1_blocks(p, 1).await?;
    transact(
        p,
        f.admin,
        unzen,
        MockUnzenInbox::setCoreStateCall {
            _nextProposalId: U48::from(s + 1),
            _lastFinalizedProposalId: U48::from(s),
            _lastFinalizedBlockHash: hash,
        }
        .abi_encode(),
    )
    .await?;
    let mut trace =
        Trace { f, inputs, preconfirmation, endpoint: None, stopped_at: None, rows: vec![] };
    trace.sample(1, None).await?;
    transact(
        p,
        GENESIS_SETTER,
        f.inbox,
        IEtnaInbox::setEtnaGenesisCall { _s: U48::from(s) }.abi_encode(),
    )
    .await?;
    trace.sample(2, None).await?;
    mine_l1_blocks(p, 4).await?;
    trace.sample(3, None).await?;
    // Exercise the full historical read at the nonzero start before
    // launching the app. The client will later supply its own target.
    let pin = p.get_block_by_number(BlockNumberOrTag::Finalized).await?.context("L1 start")?;
    let origin = abci::app::trust::CheckpointTarget {
        l1_number: pin.header.number,
        l1_hash: pin.header.hash,
        height: s,
        hash,
        comet_hash: Some(B256::ZERO),
        generation: 0,
        inbox: f.inbox,
    };
    check_pin_at(f, &origin, s).await?;
    ensure!(check_pin_at(f, &origin, 0).await.is_err(), "start treated as fresh genesis");
    let mut c = f.start_consensus().await?;
    let result = trace.active(&mut c).await;
    let stopped = c.stop().await;
    result?;
    stopped?;
    Ok(trace.rows)
}

async fn replay(inputs: [u64; 3]) -> Result<()> {
    let [s, stale, early] = inputs;
    ensure!((1..=2).contains(&s) && stale <= 1 && early <= 1);
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let mut f = ContractFixture::deploy_switching(30).await?;
    let result = observe(&mut f, inputs).await;
    let l2 = f.l2.stop().await;
    let l1 = f.anvil.stop().await;
    let rows = result?;
    l2?;
    l1?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    replay(serde_json::from_str(&env::var("ETNA_SWITCH_INPUTS")?)?).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn plain_late() -> Result<()> {
    replay([1, 0, 0]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn stale_early() -> Result<()> {
    replay([1, 1, 1]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn longer_early() -> Result<()> {
    replay([2, 0, 1]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn longer_stale_late() -> Result<()> {
    replay([2, 1, 0]).await
}
