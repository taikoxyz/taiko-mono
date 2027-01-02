//! Read back governance transitions on the fixture's deployed Inbox.

use abci::{l1::layout::inbox, types::GenerationRecord};
use alloy::sol_types::SolCall;
use alloy_eips::BlockId;
use alloy_primitives::U256;
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use test_harness::{dev_signer, mine_l1_blocks};

use super::recovery::recover_and_finalize;
use crate::contracts_support::{
    ContractFixture,
    contracts::{IEtnaInbox, MAX_ANCHOR_AGE, transact},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Authority {
    pub generation: u64,
    pub nonce: u64,
    pub record: GenerationRecord,
}

pub async fn record(f: &ContractFixture, generation: u64) -> Result<GenerationRecord> {
    let mut words = [U256::ZERO; 5];
    for (word, slot) in words.iter_mut().zip(inbox::generation_slots(generation)) {
        *word = f.anvil.provider.get_storage_at(f.inbox, slot.into()).await?;
    }
    let stored = inbox::decode_generation_record(words).context("reserved generation bits")?;
    ensure!(stored.l1_number != 0, "missing generation {generation}");
    Ok(stored)
}

pub(crate) async fn counters(f: &ContractFixture, at: Option<BlockId>) -> Result<(u64, u64)> {
    let inbox = IEtnaInbox::new(f.inbox, &f.anvil.provider);
    let at = at.unwrap_or_else(BlockId::latest);
    let generation = inbox.recoveryGeneration().block(at).call().await?;
    let nonce = inbox.recoveryNonce().block(at).call().await?;
    Ok((generation.to(), nonce.try_into()?))
}

pub async fn authority(f: &ContractFixture) -> Result<Authority> {
    let (generation, nonce) = counters(f, None).await?;
    Ok(Authority { generation, nonce, record: record(f, generation).await? })
}

// This fixture has no scheduled stop and recovers with rules zero. Neither
// operation should change the anchor facts below or rewrite any earlier record.
async fn preserved(f: &ContractFixture, cut: u64, through: u64) -> Result<Vec<U256>> {
    let fixed = [
        inbox::CONFIG_HASH,
        inbox::LAST_CHECKPOINT_HEIGHT,
        inbox::LAST_CHECKPOINT_HASH,
        inbox::FALLBACK_KEYS_HASH,
        inbox::MIN_TOTAL_STAKE,
        inbox::RULES_SCHEDULE,
    ];
    let mut words = Vec::new();
    for slot in fixed
        .map(inbox::slot)
        .into_iter()
        .chain(inbox::landing_record_slots(cut))
        .chain((0..=through).flat_map(inbox::generation_slots))
    {
        words.push(f.anvil.provider.get_storage_at(f.inbox, slot.into()).await?);
    }
    Ok(words)
}

pub async fn recover(f: &ContractFixture, cut: u64) -> Result<Authority> {
    let before = authority(f).await?;
    ensure!(f.checkpoint().await?.0 == cut, "wrong recovery checkpoint");
    let keep = preserved(f, cut, before.generation).await?;
    let receipt_block = recover_and_finalize(f, cut).await?;
    let after = authority(f).await?;
    ensure!(
        after.generation == before.generation + 1 &&
            after.nonce == before.nonce + 1 &&
            preserved(f, cut, before.generation).await? == keep,
        "unexpected recovery transition"
    );

    // The helper mines additional blocks. Verify the transition at the
    // recorded L1 block itself, including when two generations share a cut.
    let r = after.record.l1_number;
    let block = f.anvil.provider.get_block_by_number(r.into()).await?.context("recovery block")?;
    let expected = GenerationRecord {
        start_height: cut,
        l1_number: block.header.number,
        l1_timestamp: block.header.timestamp,
        fallback_keys_hash: f.fallback_keys.hash(),
        max_anchor_age: MAX_ANCHOR_AGE,
    };
    ensure!(
        after.record == expected &&
            r == receipt_block &&
            r > before.record.l1_number &&
            counters(f, Some(BlockId::number(r - 1))).await? ==
                (before.generation, before.nonce) &&
            counters(f, Some(BlockId::number(r))).await? == (after.generation, after.nonce),
        "invalid generation {} record",
        after.generation
    );
    Ok(after)
}

pub async fn invalidate(f: &ContractFixture) -> Result<Authority> {
    let p = &f.anvil.provider;
    let before = authority(f).await?;
    let cut = f.checkpoint().await?.0;
    let keep = preserved(f, cut, before.generation).await?;
    // ContractFixture initializes the proxy with this same local owner.
    let owner = dev_signer().address();
    let call = IEtnaInbox::invalidateRecoveryNonceCall {
        _expectedRecoveryNonce: U256::from(before.nonce),
    };
    let receipt = transact(p, owner, f.inbox, call.abi_encode()).await?;
    let event =
        receipt.decoded_log::<IEtnaInbox::RecoveryNonceInvalidated>().context("nonce event")?;
    ensure!(event.data.oldNonce == U256::from(before.nonce), "wrong invalidated nonce");
    mine_l1_blocks(p, 3).await?;
    let after = authority(f).await?;
    let expected = Authority { nonce: before.nonce + 1, ..before };
    ensure!(
        after == expected && preserved(f, cut, before.generation).await? == keep,
        "nonce invalidation changed other Inbox state"
    );
    Ok(after)
}
