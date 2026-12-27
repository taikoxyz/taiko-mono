//! Actual pinned-contract landing scenarios. Docker scenarios use real Osaka blob transactions.
mod support;

use alloy_primitives::B256;
use alloy_provider::Provider;
use anyhow::Result;
use lander::PreparedBatch;
use support::{
    ContractFixture,
    contracts::{land, land_as},
    fixtures::FixtureChain,
};
use test_harness::{dev_signer, mine_l1_blocks, staker};

/// The mock verifier compares the Inbox's own statement, so a landing binds the input, the leaves,
/// the blobs and the parent record.
async fn assert_landed(fixture: &ContractFixture, batch: &PreparedBatch) -> Result<()> {
    assert!(land(&fixture.anvil.provider, batch).await?.status());
    assert_eq!(
        fixture.checkpoint().await?,
        (batch.input.lastHeight.to(), batch.input.lastBlockHash)
    );
    Ok(())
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
    fixture.expect_statement(prefix.statement_hash).await?;
    assert!(land_as(p, staker(1), &prefix).await?.status());
    assert_eq!(fixture.checkpoint().await?.0, c);
    fixture.expect_statement(original.statement_hash).await?;
    assert_landed(&fixture, &original).await?;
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
    assert_eq!(fixture.checkpoint().await?, (0, fixture.parent_header.hash_slow()));
    fixture.anvil.stop().await
}
