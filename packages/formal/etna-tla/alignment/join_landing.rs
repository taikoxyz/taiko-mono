//! Land an exact committed prefix while the fixture has no competing lander.

use std::{sync::Arc, time::Duration};

use abci::{app::trust::CheckpointTarget, l1::layout::inbox::LandingRecord};
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{
    batch::BatchBuilder,
    comet::{CometSource, HttpCometSource},
    l1::{LandingSource, RpcLandingSource},
};
use test_harness::{ContractConsensus, finalized_number};

use crate::contracts_support::{
    ContractFixture,
    contracts::{self, IEtnaInbox},
};

/// Read the Inbox at a canonical L1 block. Keep the L1 identity so the
/// held inclusion can be checked again before and after finality.
pub async fn checkpoint_at(
    f: &ContractFixture,
    at: BlockNumberOrTag,
    expected: (u64, B256),
) -> Result<(u64, B256)> {
    let p = &f.anvil.provider;
    let block = p.get_block_by_number(at).await?.context("missing L1 block")?;
    let pin = BlockId::hash_canonical(block.header.hash);
    let checkpoint = IEtnaInbox::new(f.inbox, p).lastCheckpoint().block(pin).call().await?;
    ensure!(
        (checkpoint.height.to::<u64>(), checkpoint.blockHash) == expected,
        "wrong checkpoint at L1 {at:?}"
    );
    Ok((block.header.number, block.header.hash))
}

/// Finality may have advanced since the worker matched the target. Read all
/// three Inbox views at that exact canonical block, including at L2 genesis.
pub async fn check_pin(f: &ContractFixture, matched: &CheckpointTarget) -> Result<()> {
    check_pin_at(f, matched, 0).await
}

/// Bind a switching network to the last Unzen header, even after the first landing.
pub async fn check_pin_at(
    f: &ContractFixture,
    matched: &CheckpointTarget,
    start: u64,
) -> Result<()> {
    let p = &f.anvil.provider;
    let finalized = finalized_number(p).await?;
    ensure!(
        matched.inbox == f.inbox &&
            f.parent_header.number == start &&
            (matched.height != start || matched.hash == f.parent_header.hash_slow()),
        "wrong Inbox or genesis"
    );
    let block =
        p.get_block_by_number(matched.l1_number.into()).await?.context("matched L1 block")?;
    let at = BlockId::hash_canonical(block.header.hash);
    let inbox = IEtnaInbox::new(f.inbox, p);
    let checkpoint = inbox.lastCheckpoint().block(at).call().await?;
    let generation = inbox.recoveryGeneration().block(at).call().await?;
    let saved = inbox.landings(U256::from(matched.height)).block(at).call().await?;
    check_history(
        matched,
        start,
        finalized,
        (block.header.number, block.header.hash),
        generation.to(),
        (checkpoint.height.to(), checkpoint.blockHash),
        LandingRecord {
            parent_height: saved.parentHeight.to(),
            generation: saved.generation.to(),
            el_hash: saved.elHash,
            comet_hash: saved.cometHash,
        },
    )
}

fn check_history(
    matched: &CheckpointTarget,
    start_height: u64,
    finalized: u64,
    pin: (u64, B256),
    generation: u64,
    checkpoint: (u64, B256),
    saved: LandingRecord,
) -> Result<()> {
    ensure!(
        pin.0 <= finalized && pin == (matched.l1_number, matched.l1_hash),
        "target is not on the finalized L1 chain"
    );
    ensure!(
        generation == 0 &&
            matched.generation == generation &&
            saved.generation == generation &&
            checkpoint == (matched.height, matched.hash) &&
            saved.valid_at(matched.height, start_height) &&
            saved.el_hash == matched.hash &&
            Some(saved.comet_hash) == matched.comet_hash,
        "historical Inbox differs from the ready target at L1 {}",
        pin.0
    );
    Ok(())
}

#[test]
fn rejects_wrong_historical_evidence() {
    let pin = (20, B256::repeat_byte(1));
    let hash = B256::repeat_byte(2);
    let comet = B256::repeat_byte(3);
    let mut target = CheckpointTarget {
        l1_number: pin.0,
        l1_hash: pin.1,
        height: 8,
        hash,
        comet_hash: Some(comet),
        generation: 0,
        inbox: alloy_primitives::Address::repeat_byte(4),
    };
    let saved = LandingRecord { parent_height: 3, generation: 0, el_hash: hash, comet_hash: comet };
    let check = |finalized, header, generation, checkpoint, record| {
        check_history(&target, 0, finalized, header, generation, checkpoint, record).is_ok()
    };
    assert!(check(21, pin, 0, (8, hash), saved));
    assert!(!check(19, pin, 0, (8, hash), saved));
    assert!(!check(21, (19, pin.1), 0, (8, hash), saved));
    assert!(!check(21, (20, hash), 0, (8, hash), saved));
    assert!(!check(21, pin, 1, (8, hash), saved));
    assert!(!check(21, pin, 0, (7, hash), saved));
    assert!(!check(21, pin, 0, (8, comet), saved));
    for stale in [
        LandingRecord { generation: 1, ..saved },
        LandingRecord { el_hash: comet, ..saved },
        LandingRecord { comet_hash: hash, ..saved },
    ] {
        assert!(!check(21, pin, 0, (8, hash), stale));
    }
    target.height = 0;
    target.comet_hash = Some(B256::ZERO);
    let start = LandingRecord { parent_height: 0, comet_hash: B256::ZERO, ..saved };
    assert!(check_history(&target, 0, 20, pin, 0, (0, hash), start).is_ok());
    target.comet_hash = None;
    assert!(check_history(&target, 0, 20, pin, 0, (0, hash), start).is_err());

    // A nonzero start is also self-linked. At a later landing the
    // recorded parent must not precede it, even if both hashes match.
    target.height = 2;
    target.comet_hash = Some(B256::ZERO);
    let switch = LandingRecord { parent_height: 2, ..start };
    assert!(check_history(&target, 2, 20, pin, 0, (2, hash), switch).is_ok());
    assert!(check_history(&target, 0, 20, pin, 0, (2, hash), switch).is_err());
    target.comet_hash = Some(comet);
    assert!(check_history(&target, 2, 20, pin, 0, (2, hash), saved).is_err());
    target.height = 4;
    for parent_height in 0..=4 {
        let later = LandingRecord { parent_height, ..saved };
        assert_eq!(
            check_history(&target, 2, 20, pin, 0, (4, hash), later).is_ok(),
            matches!(parent_height, 2 | 3)
        );
    }
}

async fn landing(f: &ContractFixture, height: u64) -> Result<IEtnaInbox::Landing> {
    Ok(IEtnaInbox::new(f.inbox, &f.anvil.provider).landings(U256::from(height)).call().await?)
}

/// Check the current endpoint without sending a transaction. There is no Comet block zero.
pub async fn cut(f: &ContractFixture, c: &ContractConsensus, tip: u64) -> Result<()> {
    let saved = landing(f, tip).await?;
    let el = f.l2.provider.get_block_by_number(tip.into()).await?.context("canonical EL block")?;
    ensure!(
        el.header.number == tip &&
            saved.elHash == el.header.hash &&
            f.checkpoint().await? == (tip, saved.elHash),
        "Inbox and EL disagree at {tip}"
    );
    if tip == 0 {
        ensure!(
            saved.parentHeight.is_zero() &&
                saved.generation.is_zero() &&
                saved.elHash == f.parent_header.hash_slow() &&
                saved.cometHash.is_zero(),
            "unexpected genesis landing"
        );
        return Ok(())
    }
    let generation = abci::rules::decode_extra_data_prefix(&el.header.extra_data)?.generation;
    ensure!(
        saved.parentHeight.to::<u64>() < tip &&
            saved.generation.to::<u64>() == generation &&
            !saved.cometHash.is_zero(),
        "invalid landing at {tip}"
    );
    for rpc in [&c.cmt, c.peers.get(1).context("second validator")?] {
        let source = HttpCometSource::new(rpc.url(), Duration::from_secs(10))?;
        let block = source.block(tip).await?;
        ensure!(
            block.comet_hash == saved.cometHash &&
                block.execution.header.hash_slow() == saved.elHash,
            "Comet and Inbox disagree at {tip}"
        );
    }
    Ok(())
}

/// The caller waits for a decided tip and advances L1 after submission.
pub async fn land(f: &ContractFixture, c: &ContractConsensus, parent: u64, tip: u64) -> Result<()> {
    submit(f, c, parent, tip).await?;
    cut(f, c, tip).await
}

/// Verify the prepared range, receipt and retained parent. Callers check
/// the canonical EL and Comet blocks on their participating validators.
pub async fn submit(
    f: &ContractFixture,
    c: &ContractConsensus,
    parent: u64,
    tip: u64,
) -> Result<()> {
    ensure!(tip > parent, "empty landing ({parent}, {tip}]");
    let p = &f.anvil.provider;
    let source = Arc::new(RpcLandingSource::new(p.clone(), f.params.clone()));
    let snapshot = source.snapshot().await?;
    let previous = landing(f, parent).await?;
    ensure!(
        snapshot.checkpoint_height == parent &&
            snapshot.checkpoint_hash == previous.elHash &&
            snapshot.checkpoint_comet_hash == previous.cometHash,
        "landing does not start at checkpoint {parent}"
    );
    let comet = Arc::new(HttpCometSource::new(c.cmt.url(), Duration::from_secs(10))?);
    let count = usize::try_from(tip - parent)?;
    let builder = BatchBuilder::new(comet, source, count);
    // Check the chain ID and progress, but cap selection at the requested endpoint.
    ensure!(builder.tip(&snapshot).await? >= tip, "undecided height {tip}");
    let batch = builder.prepare(snapshot, tip, count).await?.context("missing batch")?;
    ensure!(
        batch.input.parentHeight == U256::from(parent) &&
            batch.input.lastHeight == U256::from(tip) &&
            batch.block_count() == count,
        "incomplete batch ({parent}, {tip}]"
    );
    f.expect_statement(batch.statement_hash).await?;
    let receipt = contracts::land(p, &batch).await?;
    ensure!(receipt.status() && receipt.to == Some(f.inbox), "landing failed");
    let event = receipt.decoded_log::<IEtnaInbox::Landed>().context("Landed event")?;
    ensure!(
        event.address == f.inbox &&
            event.data.parentHeight == batch.input.parentHeight &&
            event.data.checkpointHeight == batch.input.parentHeight &&
            event.data.lastHeight == batch.input.lastHeight,
        "unexpected Landed event"
    );
    let saved = landing(f, tip).await?;
    ensure!(
        saved.parentHeight.to::<u64>() == parent &&
            saved.generation.to::<u64>() == batch.snapshot.generation &&
            saved.elHash == batch.input.lastBlockHash &&
            saved.cometHash == batch.input.lastCometHash &&
            landing(f, parent).await? == previous,
        "unexpected landing records for ({parent}, {tip}]"
    );
    Ok(())
}
