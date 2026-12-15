//! Check the execution block byte limit against the pinned EL.

use abci::{Engine, HeaderInputs, Store, engine::PayloadVerdict, rules};
use alloy::{
    consensus::{SignableTransaction, TxEip1559, TxEnvelope, TxLegacy},
    signers::SignerSync,
};
use alloy_eips::eip2718::Encodable2718;
use alloy_primitives::{Address, Bytes, TxKind, U256, address};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use std::time::Duration;
use test_harness::{Devnet, DevnetSpec, dev_signer};

const RECIPIENT: Address = address!("00000000000000000000000000000000000f0ced");

fn sign_tx(tx: TxEip1559) -> Result<TxEnvelope> {
    let sig = dev_signer().sign_hash_sync(&tx.signature_hash())?;
    Ok(TxEnvelope::Eip1559(tx.into_signed(sig)))
}

fn sign_legacy(tx: TxLegacy) -> Result<TxEnvelope> {
    let sig = dev_signer().sign_hash_sync(&tx.signature_hash())?;
    Ok(TxEnvelope::Legacy(tx.into_signed(sig)))
}

/// The EL fills a block to within its 16-byte header slack of the 124,000-byte bound, and counts
/// legacy transactions as the client does, so the client accepts what it builds.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn el_builds_fill_the_raw_execution_bound_and_pass_it() -> Result<()> {
    use alloy_rlp::Encodable;
    let mut d = Devnet::start(DevnetSpec::default()).await?;
    d.wait_for_height(0, 3, Duration::from_secs(60)).await?;
    d.node_stop(0).await?;
    let parent = Store::new(d.app_data_dir(0)).load()?.context("persisted parent")?;
    let engine = d.rpc_engine(0)?;
    let params = d.params();
    let expected = rules::expected_header(&HeaderInputs {
        height: parent.last_height + 1,
        parent: &parent.parent,
        anchor: &parent.anchor,
        bft_time_secs: parent.parent.timestamp + 1,
        generation: parent.generation,
        miss_bitmap: 0,
        params,
        min_base_fee: protocol::shasta::constants::min_base_fee_for_chain(params.l2_chain_id),
        beneficiary: params.fee_recipient,
    })?;
    let nonce = d.l2_provider(0).get_transaction_count(dev_signer().address()).await?;
    let attrs_for = |txs: &[TxEnvelope]| {
        rules::payload_attributes(
            &expected,
            parent.anchor.hash,
            Some(protocol::shasta::encode_transactions(txs)),
        )
    };

    // Grow one transaction until the EL leaves it out, then step back to the largest it builds.
    let mut input_size = 123_000usize;
    let mut largest = None;
    for _ in 0..32 {
        let tx = sign_tx(TxEip1559 {
            chain_id: d.params().l2_chain_id,
            nonce,
            // Leave room for the Amsterdam calldata floor of 64 gas per byte.
            gas_limit: 8_000_000,
            max_fee_per_gas: 10_000_000_000,
            max_priority_fee_per_gas: 1_000_000_000,
            to: TxKind::Call(RECIPIENT),
            input: Bytes::from(vec![0; input_size]),
            ..Default::default()
        })?;
        let block = engine.build_block(parent.parent.hash, attrs_for(&[tx])).await?;
        let length = block.length();
        ensure!(length <= 124_000, "the EL built a {length}-byte executionBlock");
        if block.transactions.is_empty() {
            input_size -= 1;
        } else if length + 16 >= 124_000 {
            largest = Some(block);
            break;
        } else {
            input_size += 124_000 - length;
        }
    }
    let largest = largest.context("a block within 16 bytes of the bound")?;

    // Eight legacy transactions sized to 124,001 bytes in the client's measure (RLP strings of the
    // EIP-2718 bytes) are 24 bytes shorter in block-body form, inside the EL's 16-byte header
    // slack: an EL counting block-body form would include all eight and build a block the client
    // rejects. They are sized against a probe 24 bytes shorter, which the EL builds whole.
    const LEGACY: u64 = 8;
    const LEGACY_INPUT: usize = 15_000;
    let legacy_txs = |last_input: usize| {
        (0..LEGACY)
            .map(|i| {
                sign_legacy(TxLegacy {
                    chain_id: Some(d.params().l2_chain_id),
                    nonce: nonce + i,
                    gas_price: 10_000_000_000,
                    gas_limit: 1_200_000,
                    to: TxKind::Call(RECIPIENT),
                    value: U256::ZERO,
                    input: Bytes::from(vec![
                        0;
                        if i + 1 == LEGACY { last_input } else { LEGACY_INPUT }
                    ]),
                })
            })
            .collect::<Result<Vec<_>>>()
    };
    let mut last_input = 17_000usize;
    let mut probe = None;
    for _ in 0..8 {
        let txs = legacy_txs(last_input)?;
        let block = engine.build_block(parent.parent.hash, attrs_for(&txs)).await?;
        ensure!(
            block.transactions.len() == txs.len(),
            "all legacy transactions must execute: last input {last_input}, raw {}",
            block.length()
        );
        let length = block.length();
        if length == 124_001 - 24 {
            probe = Some(block);
            break;
        }
        last_input = last_input
            .checked_add_signed(124_001 - 24 - length as isize)
            .context("legacy input sizing")?;
    }
    let probe = probe.context("legacy transactions measuring 123,977 bytes")?;
    let legacy = legacy_txs(last_input + 24)?;
    let offered = abci::envelope::ExecutionBlock {
        header: probe.header,
        transactions: legacy.iter().map(|tx| tx.encoded_2718().into()).collect(),
    };
    assert_eq!(offered.length(), 124_001);
    let full = engine.build_block(parent.parent.hash, attrs_for(&legacy)).await?;
    ensure!(
        full.transactions.len() as u64 == LEGACY - 1 &&
            full.transactions.iter().all(|tx| tx[0] >= 0xc0),
        "the EL must leave out only the last legacy transaction"
    );
    for block in [full, largest] {
        abci::app::check_execution_size(&block)?;
        rules::check_header(&block.header, &expected)?;
        assert_eq!(engine.new_payload(&block).await?, PayloadVerdict::Valid);
    }
    d.stop().await
}
