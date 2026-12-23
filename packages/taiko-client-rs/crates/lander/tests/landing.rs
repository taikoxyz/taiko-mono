//! Actual pinned-contract landing scenarios. Docker scenarios use real Osaka blob transactions.
mod support;

use alloy::{consensus::Transaction, rpc::types::TransactionReceipt, sol_types::SolCall};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result};
use lander::{PreparedBatch, contracts::IEtnaInbox::landCall};
use support::{
    ContractFixture,
    contracts::{EtnaSignalService, IEtnaInbox, land, land_as, view},
    fixtures::FixtureChain,
};
use test_harness::{dev_signer, mine_l1_blocks};

async fn assert_landed(
    fixture: &ContractFixture,
    batch: &PreparedBatch,
) -> Result<TransactionReceipt> {
    let p = &fixture.anvil.provider;
    let receipt = land(p, batch).await?;
    let hash = receipt.transaction_hash;
    assert!(receipt.status());
    assert_eq!(receipt.to, Some(fixture.inbox));
    assert_eq!(
        receipt.blob_gas_used,
        Some(131_072 * u64::try_from(batch.blobs.versioned_hashes.len())?)
    );
    let event = receipt.decoded_log::<IEtnaInbox::Landed>().context("Landed event")?;
    assert_eq!(event.data.parentHeight, batch.input.parentHeight);
    assert_eq!(event.data.checkpointHeight, U256::from(batch.snapshot.checkpoint_height));
    assert_eq!(event.data.lastHeight, batch.input.lastHeight);
    let tx = p.get_transaction_by_hash(hash).await?.context("landing transaction")?;
    assert_eq!(tx.inner.blob_versioned_hashes(), Some(batch.blobs.versioned_hashes.as_slice()));
    let decoded = landCall::abi_decode(tx.inner.input())?;
    assert_eq!(decoded._proof.as_ref(), &[0]);
    assert_eq!(decoded._input, batch.input);
    assert_eq!(decoded._leaves, batch.leaves);
    assert_eq!(
        fixture.checkpoint().await?,
        (batch.input.lastHeight.to(), batch.input.lastBlockHash)
    );
    // The landed record holds the terminal EL and Comet hashes.
    let record =
        view(p, fixture.inbox, IEtnaInbox::landingsCall { _height: batch.input.lastHeight }, None)
            .await?;
    assert_eq!(
        (record.parentHeight, record.elHash, record.cometHash),
        (batch.input.parentHeight.to(), batch.input.lastBlockHash, batch.input.lastCometHash)
    );
    let saved = view(
        p,
        fixture.signal,
        EtnaSignalService::getCheckpointCall {
            _blockNumber: batch.input.lastHeight.to::<u64>().try_into()?,
        },
        None,
    )
    .await?;
    // The root-only SignalService keeps the state root alone and answers a zero hash.
    assert_eq!(saved.blockHash, B256::ZERO);
    assert_eq!(saved.stateRoot, batch.input.lastStateRoot);
    Ok(receipt)
}

#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn lander_actual_contract_blob_landing_in_consecutive_batches() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let p = &fixture.anvil.provider;
    let mut chain = FixtureChain::new(&fixture)?;
    chain.extend(&fixture, 6).await?;
    let first = chain.prepare(&fixture, 6).await?;
    fixture.expect_statement(first.statement_hash).await?;
    assert_landed(&fixture, &first).await?;
    for last in [12, 18, 24] {
        mine_l1_blocks(p, 3).await?;
        chain.extend(&fixture, last).await?;
        let next = chain.prepare(&fixture, last).await?;
        assert_eq!(next.input.lastHeight, last);
        fixture.expect_statement(next.statement_hash).await?;
        assert_landed(&fixture, &next).await?;
    }
    fixture.anvil.stop().await
}

#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn lander_competing_sender_partial_progress_keeps_original_batch() -> Result<()> {
    let c = 5u64;
    let fixture = ContractFixture::deploy().await?;
    let p = &fixture.anvil.provider;
    let mut chain = FixtureChain::new(&fixture)?;
    chain.extend(&fixture, 12).await?;
    let original = chain.prepare(&fixture, 12).await?;
    let prefix = chain.prepare(&fixture, c).await?;
    let other = "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d".parse()?;
    fixture.expect_statement(prefix.statement_hash).await?;
    assert!(land_as(p, other, &prefix).await?.status());
    assert_eq!(fixture.checkpoint().await?.0, c);
    let at_c =
        view(p, fixture.inbox, IEtnaInbox::landingsCall { _height: U256::from(c) }, None).await?;
    assert_eq!(original.leaves.len(), 11);
    assert_eq!(
        (at_c.elHash, at_c.cometHash),
        (prefix.input.lastBlockHash, prefix.input.lastCometHash)
    );
    assert_eq!(
        original.leaves[usize::try_from(c - 1)?],
        lander::statement::cut_leaf(c, at_c.elHash, at_c.cometHash)
    );
    fixture.expect_statement(original.statement_hash).await?;
    let landed = land(p, &original).await?;
    assert!(landed.status());
    let event = landed.decoded_log::<IEtnaInbox::Landed>().context("overlap landed")?;
    assert_eq!(
        (event.data.parentHeight, event.data.checkpointHeight, event.data.lastHeight),
        (U256::ZERO, U256::from(c), U256::from(12))
    );
    assert_eq!(fixture.checkpoint().await?.0, 12);
    fixture.anvil.stop().await
}

#[tokio::test]
#[ignore = "requires Docker: actual statement-bound verifier"]
async fn lander_statement_mismatch_is_refused_at_estimation() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let mut chain = FixtureChain::new(&fixture)?;
    chain.extend(&fixture, 6).await?;
    let batch = chain.prepare(&fixture, 6).await?;
    fixture.expect_statement(B256::repeat_byte(0xee)).await?;
    let p = &fixture.anvil.provider;
    let before = p.get_transaction_count(dev_signer().address()).pending().await?;
    let error = land(p, &batch).await.unwrap_err();
    assert!(matches!(error.downcast_ref(), Some(lander::LanderError::Reverted(_))), "{error:#}");
    assert_eq!(p.get_transaction_count(dev_signer().address()).pending().await?, before);
    assert_eq!(fixture.checkpoint().await?, (0, fixture.genesis.genesis_hash));
    assert_eq!(
        view(&fixture.anvil.provider, fixture.inbox, IEtnaInbox::fallbackKeysHashCall {}, None)
            .await?,
        fixture.fallback_keys.hash()
    );
    fixture.anvil.stop().await
}
