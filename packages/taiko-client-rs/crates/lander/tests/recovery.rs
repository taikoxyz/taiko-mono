//! An actual blob landing whose L1 reference is past the BLOCKHASH window: estimation and
//! execution both resolve it through the EIP-2935 history contract.
mod support;

use alloy_consensus::Transaction;
use alloy_primitives::{B256, Bytes, U256, address, keccak256};
use alloy_provider::Provider;
use anyhow::{Context, Result};
use lander::SidecarMode;
use support::{ContractFixture, contracts::land, fixtures::FixtureChain};
use test_harness::{anvil_request, mine_l1_blocks};

#[tokio::test]
#[ignore = "requires Docker: reference past the BLOCKHASH window"]
async fn lander_lands_a_reference_past_the_blockhash_window() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let p = &fixture.anvil.provider;
    let mut chain = FixtureChain::new(&fixture).await?;
    chain.extend(&fixture, 6).await?;
    let request = chain.prepare(&fixture, 6, SidecarMode::Eip7594).await?;
    fixture.expect_statement(request.batch.statement_hash).await?;
    let reference = request.batch.input.l1ReferenceBlockNumber.to::<u64>();
    let reference_hash =
        keccak256(request.batch.reference_headers.first().context("reference header")?);
    let history = address!("0000f90827f1c53a10cb7a02335b175320002935");
    anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([false])).await?;
    let head = p.get_block_number().await?;
    assert!(head <= reference + 300);
    // The landing is estimated and mined well past the 256-block BLOCKHASH window, so both
    // resolve the reference through the history contract.
    mine_l1_blocks(p, reference + 300 - head).await?;
    assert_eq!(
        B256::from(p.get_storage_at(history, U256::from(reference % 8191)).await?),
        reference_hash
    );
    anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
    let mined = land(p, &request).await?;
    assert!(mined.block_number.context("receipt height")? - reference > 300);
    assert!(mined.status(), "an EIP-2935 reference must land; gas used {}", mined.gas_used);
    assert_eq!(fixture.checkpoint().await?, (6, request.batch.input.lastBlockHash));
    let included =
        p.get_transaction_by_hash(mined.transaction_hash).await?.context("included transaction")?;
    assert_eq!(
        included.inner.input().as_ref(),
        lander::tx::land_calldata(&request.batch, &Bytes::from_static(&[0]))
    );
    assert_eq!(
        included.inner.blob_versioned_hashes(),
        Some(request.batch.blobs.versioned_hashes.as_slice())
    );
    fixture.anvil.stop().await
}
