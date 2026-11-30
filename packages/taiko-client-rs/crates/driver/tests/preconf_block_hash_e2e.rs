//! E2E test for a preconfirmation payload whose built block does not have the block hash the
//! payload carries: the block is not inserted, and the head, the safe block and the L1 origin of
//! its height stay as they were.
//!
//! Runs against the shared docker L1/L2 env brought up by `tests/entrypoint.sh`; the nextest
//! `l1-shared` group (and `#[serial]` under plain `cargo test`) serializes it with the other
//! tests that mutate shared chain state.

use alloy::eips::BlockNumberOrTag;
use alloy_consensus::TxEnvelope;
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::Provider;
use alloy_rpc_types::{Transaction as RpcTransaction, eth::Block as RpcBlock};
use alloy_rpc_types_engine::{ForkchoiceState, PayloadStatusEnum};
use anyhow::{Context, Result, bail, ensure};
use driver::sync::{engine::PayloadApplier, error::EngineSubmissionError};
use protocol::shasta::{PayloadAttributesInput, build_payload_attributes};
use rpc::client::Client;
use serial_test::serial;
use test_context::test_context;
use test_harness::ShastaEnv;

/// Fetch a full L2 block by number or tag.
async fn full_block(client: &Client, tag: BlockNumberOrTag) -> Result<RpcBlock<TxEnvelope>> {
    Ok(client
        .l2_provider
        .get_block_by_number(tag)
        .full()
        .await?
        .with_context(|| format!("L2 block {tag} missing"))?
        .map_transactions(|tx: RpcTransaction| tx.into()))
}

/// Return the hash of the L2 safe block, or zero when there is none.
async fn safe_block_hash(client: &Client) -> Result<B256> {
    Ok(client
        .l2_provider
        .get_block_by_number(BlockNumberOrTag::Safe)
        .await?
        .map_or(B256::ZERO, |block| block.header.hash))
}

#[test_context(ShastaEnv)]
#[serial]
#[test_log::test(tokio::test(flavor = "multi_thread"))]
async fn discarded_preconf_payload_keeps_head_safe_block_and_l1_origin(
    env: &mut ShastaEnv,
) -> Result<()> {
    let client = Client::new(env.client_config.clone()).await?;

    let head = full_block(&client, BlockNumberOrTag::Latest).await?;
    let block_number = head.header.number;
    ensure!(block_number >= 1, "expected a non-genesis L2 head, got block {block_number}");

    // Point the safe block at the head, away from the head's parent the payload is prepared on.
    let set_safe = client
        .engine_forkchoice_updated_v2(
            ForkchoiceState {
                head_block_hash: head.header.hash,
                safe_block_hash: head.header.hash,
                finalized_block_hash: B256::ZERO,
            },
            None,
        )
        .await?;
    ensure!(
        set_safe.payload_status.status == PayloadStatusEnum::Valid,
        "setting the safe block returned {:?}",
        set_safe.payload_status.status
    );
    let safe_before = safe_block_hash(&client).await?;
    ensure!(safe_before == head.header.hash, "safe block {safe_before} is not the head");

    let l1_origin_before = client
        .l1_origin_by_id(U256::from(block_number))
        .await?
        .context("L1 origin of the head block missing")?;

    // Rebuild the head block on its parent with another coinbase, so it builds into a different
    // block, while the payload carries an unrelated block hash.
    let tx_list = {
        let txs = head.transactions.as_transactions().context("head block returned no bodies")?;
        let mut buf = Vec::new();
        alloy_rlp::encode_list(txs, &mut buf);
        Bytes::from(buf)
    };
    let payload = build_payload_attributes(PayloadAttributesInput {
        beneficiary: Address::repeat_byte(0x11),
        timestamp: head.header.timestamp,
        mix_hash: head.header.mix_hash,
        gas_limit: head.header.gas_limit,
        tx_list: Some(tx_list),
        extra_data: head.header.extra_data.clone(),
        base_fee_per_gas: U256::from(head.header.base_fee_per_gas.unwrap_or_default()),
        block_number,
        l1_block_height: l1_origin_before.l1_block_height,
        l1_block_hash: l1_origin_before.l1_block_hash,
        is_forced_inclusion: l1_origin_before.is_forced_inclusion,
        signature: l1_origin_before.signature,
        parent_beacon_block_root: None,
        anchor_transaction: None,
    });

    let carried_block_hash = B256::repeat_byte(0x42);
    let err = client
        .apply_payload(&payload, head.header.parent_hash, None, Some(carried_block_hash))
        .await
        .expect_err("a payload that does not build its block hash must be rejected");
    let EngineSubmissionError::PayloadBlockHashMismatch { expected, actual, restore_error, .. } =
        err
    else {
        bail!("unexpected error: {err}");
    };
    ensure!(expected == carried_block_hash, "mismatch reports carried hash {expected}");
    ensure!(restore_error.is_none(), "restoring the head failed: {restore_error:?}");

    let head_after = full_block(&client, BlockNumberOrTag::Latest).await?;
    ensure!(
        head_after.header.hash == head.header.hash,
        "head moved from {} to {}",
        head.header.hash,
        head_after.header.hash
    );
    let safe_after = safe_block_hash(&client).await?;
    ensure!(safe_after == safe_before, "safe block moved from {safe_before} to {safe_after}");

    let l1_origin_after = client
        .l1_origin_by_id(U256::from(block_number))
        .await?
        .context("L1 origin of the head block missing after the rejection")?;
    ensure!(
        l1_origin_after == l1_origin_before,
        "L1 origin changed from {l1_origin_before:?} to {l1_origin_after:?}"
    );

    ensure!(
        client.l2_provider.get_block_by_hash(actual).await?.is_none(),
        "the rejected block {actual} must not be inserted"
    );

    Ok(())
}
