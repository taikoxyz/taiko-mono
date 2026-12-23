//! An actual blob landing whose L1 reference is past the BLOCKHASH window: estimation and
//! execution both resolve it through the EIP-2935 history contract, up to its last block there.
mod support;

use alloy_consensus::Transaction;
use alloy_primitives::{B256, Bytes, U256, address};
use alloy_provider::Provider;
use anyhow::{Context, Result};
use lander::{
    LanderError,
    l1::{LandingSource, RpcLandingSource},
};
use support::{ContractFixture, contracts::land, fixtures::FixtureChain};
use test_harness::{anvil_request, mine_l1_blocks};

#[tokio::test]
#[ignore = "requires Docker: reference past the BLOCKHASH window"]
async fn lander_lands_a_reference_past_the_blockhash_window() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let p = &fixture.anvil.provider;
    let mut chain = FixtureChain::new(&fixture)?;
    chain.extend(&fixture, 6).await?;
    let batch = chain.prepare(&fixture, 6).await?;
    fixture.expect_statement(batch.statement_hash).await?;
    let reference = batch.input.l1ReferenceBlockNumber.to::<u64>();
    let history = address!("0000f90827f1c53a10cb7a02335b175320002935");
    anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([false])).await?;
    let head = p.get_block_number().await?;
    // The next block is the last one in which the Inbox can read the reference.
    mine_l1_blocks(p, reference + 8190 - head).await?;
    assert_eq!(
        B256::from(p.get_storage_at(history, U256::from(reference % 8191)).await?),
        batch.reference_hash
    );
    anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
    let l1 = RpcLandingSource::new(p.clone(), fixture.params.clone());
    let usable = async || {
        l1.validate_reference(&l1.snapshot().await?, reference, batch.reference_hash).await
    };
    let state: serde_json::Value = anvil_request(p, "evm_snapshot", serde_json::json!([])).await?;
    mine_l1_blocks(p, 1).await?;
    let error = land(p, &batch).await.unwrap_err();
    assert!(matches!(error.downcast_ref(), Some(LanderError::Reverted(_))), "{error}");
    assert!(matches!(usable().await, Err(LanderError::Stale(_))), "the lander builds a new batch");
    anvil_request::<bool>(p, "evm_revert", serde_json::json!([state])).await?;
    usable().await?;
    let mined = land(p, &batch).await?;
    assert_eq!(mined.block_number.context("receipt height")?, reference + 8191);
    assert!(mined.status(), "an EIP-2935 reference must land; gas used {}", mined.gas_used);
    assert_eq!(fixture.checkpoint().await?, (6, batch.input.lastBlockHash));
    let included =
        p.get_transaction_by_hash(mined.transaction_hash).await?.context("included transaction")?;
    assert_eq!(
        included.inner.input().as_ref(),
        lander::tx::land_calldata(&batch, &Bytes::from_static(&[0]))
    );
    assert_eq!(
        included.inner.blob_versioned_hashes(),
        Some(batch.blobs.versioned_hashes.as_slice())
    );
    fixture.anvil.stop().await
}
