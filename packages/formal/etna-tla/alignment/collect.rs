//! Archive overlapping landings from the same four-validator execution.
use super::{
    Archive, included, payload,
    support::{
        ContractFixture,
        contracts::{IEtnaInbox, land, land_as, receipt},
    },
};
use alloy_eips::{BlockId, BlockNumberOrTag, eip2718::Encodable2718};
use alloy_primitives::{Bytes, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{
    PreparedBatch,
    batch::BatchBuilder,
    comet::{CometSource, HttpCometSource},
    l1::{LandingSource, RpcLandingSource},
    statement::cut_leaf,
};
use std::{sync::Arc, time::Duration};
use test_harness::{ContractConsensus, set_interval_mining, staker};

async fn submit(f: &ContractFixture, batch: &PreparedBatch, rival: bool) -> Result<u64> {
    f.expect_statement(batch.statement_hash).await?;
    let p = &f.anvil.provider;
    let mined = if rival { land_as(p, staker(1), batch).await? } else { land(p, batch).await? };
    included(f, mined.transaction_hash, batch).await?;
    ensure!(
        f.checkpoint().await? == (batch.last_height(), batch.input.lastBlockHash),
        "checkpoint after landing at {}",
        batch.last_height()
    );
    mined.block_number.context("landing receipt height")
}

async fn archive(
    f: &ContractFixture,
    comet: &HttpCometSource,
    batch: PreparedBatch,
    previous: u64,
    at: BlockId,
) -> Result<Archive> {
    let input = &batch.input;
    let start = input.parentHeight.to::<u64>();
    let end = batch.last_height();
    let inbox = IEtnaInbox::new(f.inbox, &f.anvil.provider);
    let record = inbox.landings(U256::from(end)).block(at).call().await?;
    let parent = record.parentHeight.to::<u64>();
    ensure!(
        parent == previous &&
            record.generation == 0 &&
            record.elHash == input.lastBlockHash &&
            record.cometHash == input.lastCometHash,
        "landing record at {end}"
    );

    // The submitted parent height identifies the build snapshot. Its hash
    // must still be the first block's parent after a competing landing.
    ensure!(start == batch.snapshot.checkpoint_height && start <= parent && parent < end, "range");
    let parent_hash = batch.snapshot.checkpoint_hash;
    let base = inbox.landings(U256::from(start)).block(at).call().await?;
    ensure!(base.generation == 0 && base.elHash == parent_hash, "publication base at {start}");
    let sidecar = batch.blobs.sidecar;
    let versions = batch.blobs.versioned_hashes;
    ensure!(sidecar.versioned_hashes().eq(versions.iter().copied()), "sidecar hashes");
    let payload = payload::payload_in(&sidecar.blobs);
    ensure!(payload.len() == batch.blobs.payload_bytes, "payload size");
    let blocks = payload::published(&payload);
    ensure!(blocks.len() as u64 == end - start, "incomplete publication");
    let mut hash = parent_hash;
    let mut cuts = Vec::new();
    for (height, block) in (start + 1..=end).zip(blocks) {
        let decided = comet.block(height).await?;
        ensure!(block == decided.execution && block.header.number == height, "block {height}");
        ensure!(block.header.parent_hash == hash, "parent of block {height}");
        hash = block.header.hash_slow();
        if height < end {
            cuts.push(cut_leaf(height, hash, decided.comet_hash));
        } else {
            ensure!(decided.comet_hash == input.lastCometHash, "Comet tip at {end}");
            ensure!(block.header.state_root == input.lastStateRoot, "state root at {end}");
        }
    }
    ensure!(cuts == batch.leaves && hash == input.lastBlockHash, "cuts or tip at {end}");
    Ok(Archive {
        parent,
        start,
        end,
        parent_hash,
        hash: input.lastBlockHash,
        root: input.lastStateRoot,
        sidecar,
        versions,
    })
}

async fn run(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    c: u64,
) -> Result<(u64, Vec<Archive>)> {
    nodes.wait_for_height(3).await?;
    ensure!(nodes.cmt.signing_set(1).await?.len() == 4, "initial validator set");
    let comet = Arc::new(HttpCometSource::new(nodes.cmt.url(), Duration::from_secs(10))?);
    let l1 = Arc::new(RpcLandingSource::new(f.anvil.provider.clone(), f.params.clone()));
    let builder = BatchBuilder::new(comet.clone(), l1.clone(), 3);
    let genesis = l1.snapshot().await?;
    ensure!(
        genesis.checkpoint_height == 0 && genesis.checkpoint_hash == f.parent_header.hash_slow(),
        "initial checkpoint"
    );
    let tip = builder.tip(&genesis).await?;
    ensure!(tip == 3, "unsettled limit before the first landing");
    let first = builder.prepare(genesis, tip, 1).await?.context("first block")?;
    ensure!(first.last_height() == 1, "primer height");
    // U=3 holds the next proposal until the first landing. Queue one
    // ordinary transfer at each EL before allowing height 4 to execute.
    let l2 = &f.l2.provider;
    let tx = test_harness::sign_call(
        l2,
        &test_harness::dev_signer(),
        super::RECIPIENT,
        Bytes::new(),
        U256::from(123),
        0,
    )
    .await?
    .encoded_2718();
    let payment = *l2.send_raw_transaction(&tx).await?.tx_hash();
    nodes.broadcast_to_peers(&tx).await?;
    let primer = submit(f, &first, false).await?;
    nodes.wait_for_height(4).await?;
    let actual = receipt(l2, payment).await?;
    ensure!(actual.status() && actual.block_number == Some(4), "ordinary transfer at 4");

    // Freeze both jobs before the other account advances the Inbox.
    let at = l1.snapshot().await?;
    ensure!(
        at.checkpoint_height == 1 &&
            at.checkpoint_hash == first.input.lastBlockHash &&
            at.checkpoint_comet_hash == first.input.lastCometHash,
        "shared checkpoint"
    );
    let tip = builder.tip(&at).await?;
    ensure!(tip == 4, "height after the first landing");
    let full = builder.prepare(at.clone(), tip, 3).await?.context("full batch")?;
    let rival = builder.prepare(at, tip, (c - 1) as usize).await?.context("rival batch")?;
    ensure!(full.last_height() == 4 && rival.last_height() == c, "landing heights");
    let competing = submit(f, &rival, true).await?;
    let original = submit(f, &full, false).await?;

    // Read all three records under a single finalized Anvil block.
    let p = &f.anvil.provider;
    test_harness::mine_l1_blocks(p, 3).await?;
    let finalized =
        p.get_block_by_number(BlockNumberOrTag::Finalized).await?.context("finality")?;
    ensure!(
        primer < competing && competing < original && original <= finalized.header.number,
        "landing order"
    );
    let pin = BlockId::hash_canonical(finalized.header.hash);
    let last = IEtnaInbox::new(f.inbox, p).lastCheckpoint().block(pin).call().await?;
    ensure!(last.height == 4 && last.blockHash == full.input.lastBlockHash, "finalized checkpoint");
    Ok((
        last.height.to::<u64>(),
        vec![
            archive(f, &comet, first, 0, pin).await?,
            archive(f, &comet, rival, 1, pin).await?,
            archive(f, &comet, full, c, pin).await?,
        ],
    ))
}

pub(super) async fn collect(c: u64) -> Result<(u64, Vec<Archive>)> {
    ensure!(matches!(c, 2 | 3), "unexpected competing height {c}");
    let f = ContractFixture::deploy_config(4, 3).await?;
    let result: Result<_> = async {
        set_interval_mining(&f.anvil.provider, 1).await?;
        let nodes = f.start_consensus().await?;
        let result = run(&f, &nodes, c).await;
        let stopped = nodes.stop().await;
        let archives = result?;
        stopped?;
        Ok(archives)
    }
    .await;
    let l2 = f.l2.stop().await;
    let anvil = f.anvil.stop().await;
    let archives = result?;
    l2?;
    anvil?;
    Ok(archives)
}
