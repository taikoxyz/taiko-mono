//! Produce a settled G0 prefix, recover on the deployed Inbox and replace
//! only the unsettled suffix on the same four execution clients.
use crate::{
    commit,
    support::{
        ContractFixture,
        contracts::{IEtnaInbox, land, transact},
    },
};
use abci::{Store, key::ConsensusKey, l1::verify_anchor_witness, rules};
use alloy::sol_types::SolCall;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{
    batch::BatchBuilder,
    comet::{CometSource, HttpCometSource},
    l1::{LandingSource, RpcLandingSource},
};
use std::{fs, sync::Arc, time::Duration};
use test_harness::{ContractConsensus, dev_signer, finalized_number, wait_until};

pub(super) struct Generations {
    pub old: ContractConsensus,
    pub current: ContractConsensus,
    pub start_l1: u64,
    pub common: B256,
    pub prefix: abci::ExecutionBlock,
    pub old_suffix: [B256; 4],
}

// Each requested head is exactly at the unsettled limit. Wait for the
// local app and EL on every peer, including a follower still catching up.
pub(super) async fn depth(f: &ContractFixture, nodes: &ContractConsensus, head: u64) -> Result<()> {
    depth_except(f, nodes, head, None).await
}

pub(super) async fn depth_except(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    head: u64,
    away: Option<usize>,
) -> Result<()> {
    ensure!(nodes.peers.len() == 4, "expected four validators");
    nodes.wait_for_height(head).await?;
    wait_until(
        "online committed heads",
        Duration::from_secs(60),
        Duration::from_millis(150),
        || async {
            nodes.check_apps()?;
            for (i, peer) in nodes.peers.iter().enumerate() {
                if away == Some(i) {
                    continue;
                }
                let el = &nodes.formal_el(&f.l2, i).provider;
                if peer.latest_height().await? != head ||
                    peer.abci_status().await?.head != head ||
                    el.get_block_number().await? != head
                {
                    return Ok(None);
                }
            }
            Ok(Some(()))
        },
    )
    .await
}

pub(super) async fn advance(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    end: u64,
) -> Result<()> {
    advance_except(f, nodes, end, None).await
}

pub(super) async fn prepare(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    end: u64,
    away: Option<usize>,
) -> Result<lander::PreparedBatch> {
    depth_except(f, nodes, end + 3, away).await?;
    prepare_at(f, nodes, end, end + 3).await
}

pub(super) async fn prepare_at(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    end: u64,
    expected_tip: u64,
) -> Result<lander::PreparedBatch> {
    let p = &f.anvil.provider;
    let comet = Arc::new(HttpCometSource::new(nodes.cmt.url(), Duration::from_secs(10))?);
    let l1 = Arc::new(RpcLandingSource::new(p.clone(), f.params.clone()));
    let builder = BatchBuilder::new(comet.clone(), l1.clone(), 1);
    let snapshot = l1.snapshot().await?;
    let tip = builder.tip(&snapshot).await?;
    ensure!(snapshot.checkpoint_height + 1 == end && tip == expected_tip, "landing depth at {end}");
    let batch = builder.prepare(snapshot, tip, 1).await?.context("single block")?;
    let block = comet.block(end).await?;
    let hash = block.execution.header.hash_slow();
    ensure!(
        batch.last_height() == end &&
            batch.input.lastBlockHash == hash &&
            batch.input.lastCometHash == block.comet_hash,
        "batch endpoint at {end}"
    );
    f.expect_statement(batch.statement_hash).await?;
    Ok(batch)
}

pub(super) async fn advance_except(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    end: u64,
    away: Option<usize>,
) -> Result<()> {
    let batch = prepare(f, nodes, end, away).await?;
    let p = &f.anvil.provider;
    let l1 = RpcLandingSource::new(p.clone(), f.params.clone());
    let receipt = land(p, &batch).await?;
    ensure!(
        receipt.status() && f.checkpoint().await? == (end, batch.input.lastBlockHash),
        "landing {end}"
    );
    depth_except(f, nodes, end + 4, away).await?;
    let landed = l1.snapshot().await?;
    ensure!(
        landed.generation == batch.snapshot.generation &&
            landed.checkpoint_height == end &&
            landed.checkpoint_hash == batch.input.lastBlockHash &&
            landed.checkpoint_comet_hash == batch.input.lastCometHash,
        "landing record at {end}"
    );
    Ok(())
}

// Pin the nonce and deadline to the same L1 block. Check that the recovery
// transaction remains canonical once it falls under the finalized tag.
async fn activate_at(f: &ContractFixture, c: u64, common: B256, comet: B256) -> Result<u64> {
    let p = &f.anvil.provider;
    let inbox = IEtnaInbox::new(f.inbox, p);
    let latest = p.get_block_by_number(BlockNumberOrTag::Latest).await?.context("L1 head")?.header;
    let before = BlockId::hash_canonical(latest.hash);
    let nonce = inbox.recoveryNonce().block(before).call().await?;
    ensure!(inbox.recoveryGeneration().block(before).call().await? == 0, "expected G0");
    let call = IEtnaInbox::recoverCall {
        _expectedC: U256::from(c),
        _expectedRecoveryNonce: nonce,
        _validUntil: U256::from(latest.timestamp + 3600),
        _rules: Default::default(),
    };
    let receipt = transact(p, dev_signer().address(), f.inbox, call.abi_encode()).await?;
    let r = receipt.block_number.context("recovery block")?;
    wait_until(
        "finalized recovery",
        Duration::from_secs(30),
        Duration::from_millis(150),
        || async { Ok((finalized_number(p).await? >= r).then_some(())) },
    )
    .await?;
    let at = BlockId::hash_canonical(receipt.block_hash.context("recovery hash")?);
    let retained = inbox.landings(U256::from(c)).block(at).call().await?;
    ensure!(
        inbox.recoveryGeneration().block(at).call().await? == 1 &&
            inbox.recoveryNonce().block(at).call().await? == nonce + U256::from(1) &&
            retained.generation == 0 &&
            retained.elHash == common &&
            retained.cometHash == comet &&
            f.checkpoint().await? == (c, common),
        "recovery readback"
    );
    Ok(r)
}

// Check the block ID, signing power and successor's app hash independently.
pub(super) async fn confirmed(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    peer: usize,
    h: u64,
) -> Result<(B256, u8)> {
    confirmed_as(f, nodes, peer, h, &f.fallback_keys.validator_set()).await
}

pub(crate) async fn confirmed_as(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    peer: usize,
    h: u64,
    expected: &[(ConsensusKey, u64)],
) -> Result<(B256, u8)> {
    let cmt = &nodes.peers[peer];
    let signing = cmt.signing_set(h).await?;
    ensure!(signing == expected, "unexpected signing set at {h}");
    let voters = commit::check_commit(h, &signing, cmt.commit_signers(h).await?)?;
    let mut mask = 0u8;
    for (i, key) in f.keys.iter().enumerate() {
        if voters.contains(&key.pubkey().address()) {
            mask |= 1 << i;
        }
    }
    ensure!(mask.count_ones() as usize == voters.len(), "unknown signer at {h}");
    let signed = cmt.call("commit", &[("height", h.to_string())]).await?;
    let successor = cmt.call("block", &[("height", (h + 1).to_string())]).await?;
    let commit = &signed["signed_header"]["commit"];
    let id = commit["block_id"]["hash"].as_str().context("commit ID")?.parse::<B256>()?;
    let block = HttpCometSource::new(cmt.url(), Duration::from_secs(10))?.block(h).await?;
    ensure!(
        signed["canonical"] == true &&
            commit == &successor["block"]["last_commit"] &&
            signed["signed_header"]["header"]["chain_id"] == nodes.chain_id &&
            block.comet_hash == id &&
            cmt.header_app_hash(h + 1).await? == block.execution.header.hash_slow(),
        "invalid successor-confirmed commit at {h}"
    );
    Ok((id, mask))
}

// Check the full EL chain and compare the retained window with each app
// and Comet. G1 starts at c + 1, on the last block retained from G0.
async fn history(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    c: u64,
    start_l1: u64,
) -> Result<[B256; 5]> {
    let generation = u64::from(start_l1 != 0);
    ensure!(nodes.chain_id == rules::chain_id_for(&f.params, generation)?, "generation domain");
    let first = c + generation;
    let mut hashes = [B256::ZERO; 5];
    for (i, peer) in nodes.peers.iter().enumerate() {
        let el = &nodes.formal_el(&f.l2, i).provider;
        let store = Store::new(nodes.comet_home(i).with_file_name(format!("app-{i}")));
        let mut parent = f.parent_header.hash_slow();
        let mut anchor = None;
        for h in 1..=c + 4 {
            let header = el.get_block_by_number(h.into()).await?.context("canonical EL")?.header;
            let hash = header.hash;
            let extra = rules::decode_extra_data(&header.extra_data)?;
            ensure!(
                header.inner.hash_slow() == hash &&
                    header.parent_hash == parent &&
                    extra.generation == if h <= c { 0 } else { generation },
                "peer {i} EL block {h}"
            );
            parent = hash;
            if h < c {
                continue;
            }
            let expected = &mut hashes[(h - c) as usize];
            if i == 0 {
                *expected = hash;
            }
            ensure!(hash == *expected, "peer {i} diverged at {h}");
            if h < first {
                continue;
            }
            let env = peer.envelope(h).await?;
            let disk = store.load_at(h)?.context("app history")?;
            ensure!(
                env.block.header == header.inner &&
                    disk.parent.hash == hash &&
                    disk.last_height == h &&
                    disk.generation == generation &&
                    disk.chain_id == nodes.chain_id,
                "peer {i} state at {h}"
            );
            if generation == 1 {
                let recovery = disk.recovery.as_ref().context("missing recovery record")?;
                ensure!(
                    recovery.height == c &&
                        recovery.l1_number == start_l1 &&
                        recovery.el_hash == hashes[0] &&
                        recovery.fallback_keys_hash == f.fallback_keys.hash(),
                    "recovery record at {h}"
                );
                if let Some(witness) = env.anchor {
                    anchor = Some(verify_anchor_witness(&witness, f.inbox)?);
                }
                let a = anchor.as_ref().context("first G1 anchor")?;
                ensure!(
                    &disk.anchor == a &&
                        a.number >= start_l1 &&
                        extra.anchor == a.number &&
                        header.parent_beacon_block_root == Some(a.state_root) &&
                        a.inbox.recovery_generation == 1 &&
                        a.inbox.last_checkpoint_height == c &&
                        a.inbox.last_checkpoint_hash == hashes[0],
                    "G1 anchor at {h}"
                );
            }
        }
    }
    Ok(hashes)
}

pub(super) async fn recover(f: &ContractFixture) -> Result<Generations> {
    ensure!(f.keys.len() == 4 && f.params.unsettled_limit == 4, "expected four validators and U=4");
    let old = f.start_consensus().await?;
    advance(f, &old, 1).await?;
    recover_at(f, old, 1).await
}

pub(crate) async fn recover_at(
    f: &ContractFixture,
    mut old: ContractConsensus,
    c: u64,
) -> Result<Generations> {
    let prefix = old.cmt.envelope(c).await?.block;
    let (old_commit, _) = confirmed(f, &old, 0, c).await?;
    let [common, old_suffix @ ..] = history(f, &old, c, 0).await?;
    for i in 0..4 {
        old.stop_node(i).await;
    }
    let saved =
        (0..4).map(|i| fs::read(old.signing_state_path(i))).collect::<std::io::Result<Vec<_>>>()?;
    let start_l1 = activate_at(f, c, common, old_commit).await?;
    let dirs = (0..4).map(|i| f.key_storage.path().join(i.to_string())).collect();
    let current = old.formal_next(f.anvil.http.clone(), &f.l2, f.params.clone(), dirs, c).await?;
    depth(f, &current, c + 4).await?;
    confirmed(f, &current, 0, c + 1).await?;
    let [retained, suffix @ ..] = history(f, &current, c, start_l1).await?;
    ensure!(
        retained == common && suffix.iter().zip(old_suffix).all(|(a, b)| *a != b),
        "recovery did not replace exactly the suffix above {c}"
    );
    for (i, bytes) in saved.iter().enumerate() {
        ensure!(
            old.signing_state_path(i) != current.signing_state_path(i) &&
                fs::read(old.signing_state_path(i))? == *bytes &&
                current.signing_state_path(i).is_file(),
            "signing state at peer {i}"
        );
    }
    Ok(Generations { old, current, start_l1, common, prefix, old_suffix })
}
