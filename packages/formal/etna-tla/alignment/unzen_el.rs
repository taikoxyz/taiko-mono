//! Extend the canonical devnet EL by one ordinary Unzen block before starting Etna.
use std::{path::Path, time::Duration};

use abci::{L1Source, RpcL1Source, l1::verify_account_witness};
use alloy_consensus::{
    Header,
    proofs::{calculate_transaction_root, calculate_withdrawals_root},
};
use alloy_eips::{BlockId, BlockNumberOrTag, eip2718::Encodable2718};
use alloy_primitives::{Address, B256, U256, address, b256};
use alloy_provider::Provider;
use alloy_rpc_types::engine::{
    ExecutionPayloadEnvelopeV2, ExecutionPayloadFieldV2, ExecutionPayloadInputV2, ForkchoiceState,
    ForkchoiceUpdated, PayloadStatus,
};
use anyhow::{Context, Result, ensure};
use protocol::shasta::{
    AnchorTxConstructor, AnchorV4Input, PayloadAttributesInput, build_payload_attributes_with_id,
    calculate_shasta_mix_hash,
    constants::{calculate_next_block_eip4396_base_fee_from_parent_values, min_base_fee_for_chain},
    encode_extra_data, encode_transactions, unzen_active_for_chain_timestamp,
    validate_anchor_transaction,
};
use serde_json::json;
use test_harness::formal_rpc::client::{build_jwt_http_provider, read_jwt_secret};

use super::ContractFixture;

const ANCHOR: Address = address!("1670010000000000000000000000000000010001");
const IMPLEMENTATION: B256 =
    b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");

pub async fn extend(f: &ContractFixture, fork_time: u64, height: u64) -> Result<Header> {
    let el = &f.l2.provider;
    let config = f.params.switch.as_ref().context("switch configuration")?;
    ensure!(config.fork_timestamp == fork_time && fork_time > 8 && (1..=3).contains(&height));
    let chain = el.get_chain_id().await?;
    let timestamp = fork_time - 8 + 2 * height;
    ensure!(chain == 167001 && unzen_active_for_chain_timestamp(chain, timestamp)?);
    let parent = el.get_block_by_number(BlockNumberOrTag::Latest).await?.context("EL head")?.header;
    ensure!(parent.number + 1 == height && parent.timestamp < timestamp);
    ensure!(parent.hash == parent.inner.hash_slow());
    let elapsed = if parent.number == 0 {
        ensure!(parent.hash == f.l2.genesis.hash);
        0
    } else {
        let grandparent =
            el.get_block_by_number((height - 2).into()).await?.context("grandparent")?;
        ensure!(grandparent.header.hash == parent.parent_hash);
        parent.timestamp.checked_sub(grandparent.header.timestamp).context("parent timestamp")?
    };
    let base_fee = calculate_next_block_eip4396_base_fee_from_parent_values(
        parent.number,
        parent.gas_limit,
        parent.gas_used,
        elapsed,
        parent.base_fee_per_gas.context("parent base fee")?,
        min_base_fee_for_chain(chain),
    );

    // Each local proposal anchors the same real L1 header. The fixture
    // supplies the Unzen finalization record separately.
    let l1 = f.anvil.provider.get_block_by_number(1.into()).await?.context("L1 anchor")?.header;
    ensure!(l1.timestamp < timestamp && l1.hash == l1.inner.hash_slow());
    let anchor = AnchorTxConstructor::new(el.clone(), ANCHOR)
        .await?
        .assemble_anchor_v4_tx(
            parent.hash,
            AnchorV4Input {
                anchor_block_number: l1.number,
                anchor_block_hash: l1.hash,
                anchor_state_root: l1.state_root,
                l2_height: height,
                base_fee: U256::from(base_fee),
            },
        )
        .await?;
    validate_anchor_transaction(&anchor, ANCHOR, chain)?;
    let txs = [anchor];
    let mix_hash = calculate_shasta_mix_hash(parent.mix_hash, height);
    let extra = encode_extra_data(75, height);
    let attrs = build_payload_attributes_with_id(
        PayloadAttributesInput {
            beneficiary: f.params.fee_recipient,
            timestamp,
            mix_hash,
            gas_limit: parent.gas_limit,
            tx_list: Some(encode_transactions(&txs)),
            extra_data: extra.clone(),
            base_fee_per_gas: U256::from(base_fee),
            block_number: height,
            l1_block_height: None,
            l1_block_hash: None,
            is_forced_inclusion: false,
            signature: [0; 65],
            parent_beacon_block_root: None,
            anchor_transaction: None,
        },
        &parent.hash,
    );

    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/docker/jwt.hex");
    let auth = build_jwt_http_provider(
        f.l2.auth.clone(),
        read_jwt_secret(&path).context("devnet JWT")?,
        Duration::from_secs(30),
    );
    // Leave the head above the finalized genesis for the Etna switch to reconcile.
    let choice = |head| ForkchoiceState {
        head_block_hash: head,
        safe_block_hash: f.l2.genesis.hash,
        finalized_block_hash: f.l2.genesis.hash,
    };
    let start: ForkchoiceUpdated =
        auth.raw_request("engine_forkchoiceUpdatedV2".into(), (choice(parent.hash), attrs)).await?;
    ensure!(start.payload_status.is_valid(), "Unzen build: {start:?}");
    let id = start.payload_id.context("missing payload ID")?;
    let envelope: ExecutionPayloadEnvelopeV2 =
        auth.raw_request("engine_getPayloadV2".into(), (id,)).await?;
    let (payload, withdrawals) = match envelope.execution_payload {
        ExecutionPayloadFieldV2::V1(p) => (p, Vec::new()),
        ExecutionPayloadFieldV2::V2(p) => (p.payload_inner, p.withdrawals),
    };
    let block_hash = payload.block_hash;
    ensure!(payload.block_number == height && payload.parent_hash == parent.hash);
    ensure!(
        payload.transactions.len() == 1 &&
            payload.transactions[0].as_ref() == txs[0].encoded_2718().as_slice()
    );
    ensure!(withdrawals.is_empty());
    // The Unzen V2 envelope carries the hash-relevant header difficulty in blockValue.
    let tx_root = calculate_transaction_root(&txs);
    let wd_root = calculate_withdrawals_root(&withdrawals);
    let mut input = serde_json::to_value(ExecutionPayloadInputV2 {
        execution_payload: payload,
        withdrawals: Some(withdrawals),
    })?;
    input["txHash"] = json!(tx_root);
    input["withdrawalsHash"] = json!(wd_root);
    input["headerDifficulty"] = json!(u64::try_from(envelope.block_value)?);
    input["taikoBlock"] = json!(true);
    let status: PayloadStatus = auth.raw_request("engine_newPayloadV2".into(), (input,)).await?;
    ensure!(status.is_valid(), "Unzen import: {status:?}");
    let promoted: ForkchoiceUpdated = auth
        .raw_request(
            "engine_forkchoiceUpdatedV2".into(),
            (choice(block_hash), serde_json::Value::Null),
        )
        .await?;
    ensure!(promoted.payload_status.is_valid(), "Unzen promotion: {promoted:?}");
    let head =
        el.get_block_by_number(BlockNumberOrTag::Latest).await?.context("EL head readback")?.header;
    ensure!(head.hash == block_hash && head.inner.hash_slow() == block_hash);
    ensure!(
        head.number == height && head.parent_hash == parent.hash && head.timestamp == timestamp
    );
    ensure!(head.difficulty == envelope.block_value && head.transactions_root == tx_root);
    ensure!(head.slot_number.is_none() && head.block_access_list_hash.is_none());
    ensure!(
        head.extra_data == extra &&
            head.mix_hash == mix_hash &&
            head.base_fee_per_gas == Some(base_fee)
    );
    let receipt = el.get_transaction_receipt(*txs[0].tx_hash()).await?.context("anchor receipt")?;
    ensure!(
        receipt.status() &&
            receipt.block_hash == Some(block_hash) &&
            receipt.transaction_index == Some(0)
    );
    Ok(head.inner)
}

/// Re-read S after the switch as well as before it. Reuse the client's
/// eth_getProof reader against the EL and verify both proofs against S.
pub async fn check_start(f: &ContractFixture) -> Result<()> {
    let config = f.params.switch.as_ref().context("switch configuration")?;
    let el = &f.l2.provider;
    let reader = RpcL1Source::new(el.clone());
    let start = &f.parent_header;
    let block_hash = start.hash_slow();
    let block = el.get_block_by_number(start.number.into()).await?.context("canonical start")?;
    ensure!(block.header.hash == block_hash && block.header.inner == *start);
    for (proxy, expected) in [
        (
            abci::l2_signal_service_address(f.params.l2_chain_id),
            config.signal_service_implementation,
        ),
        (f.params.staking, config.staking_implementation),
    ] {
        let at = BlockId::hash_canonical(block_hash);
        let slot =
            el.get_storage_at(proxy, U256::from_be_bytes(IMPLEMENTATION.0)).block_id(at).await?;
        ensure!(
            slot == U256::from_be_bytes(expected.into_word().0),
            "implementation slot at {proxy}"
        );
        let proof = reader.account_witness(proxy, &[IMPLEMENTATION], start.number).await?;
        let verified = verify_account_witness(start.state_root, &proof, &[IMPLEMENTATION])?;
        ensure!(verified.get(IMPLEMENTATION) == Some(slot), "implementation proof at {proxy}");
        ensure!(
            !el.get_code_at(expected).block_id(at).await?.is_empty(),
            "empty implementation at {expected}"
        );
    }
    Ok(())
}
