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

/// The EL must rebuild a 124,000-byte block unchanged and trim a 124,001-byte legacy list.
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

    // Vary the tip so a short RLP signature cannot make us alternate between two input sizes.
    let mut input_size = 123_000usize;
    let mut largest = None;
    for attempt in 0..32 {
        let tx = sign_tx(TxEip1559 {
            chain_id: d.params().l2_chain_id,
            nonce,
            // Leave room for the Amsterdam calldata floor of 64 gas per byte.
            gas_limit: 8_000_000,
            max_fee_per_gas: 10_000_000_000,
            max_priority_fee_per_gas: 1_000_000_000 + attempt,
            to: TxKind::Call(RECIPIENT),
            input: Bytes::from(vec![0; input_size]),
            ..Default::default()
        })?;
        let block =
            engine.build_block(parent.parent.hash, attrs_for(std::slice::from_ref(&tx))).await?;
        let length = block.length();
        ensure!(length <= 124_000, "the EL built a {length}-byte executionBlock");
        if block.transactions.is_empty() {
            input_size -= 1;
        } else if length == 124_000 {
            ensure!(block.transactions == [Bytes::from(tx.encoded_2718())], "changed transaction");
            largest = Some(block);
            break;
        } else {
            input_size += 124_000 - length;
        }
    }
    let largest = largest.context("EL did not build an exact 124,000-byte block")?;
    // Reserving gasLimit's width for gasUsed would drop this transaction on the BAL rebuild.
    assert_eq!(largest.header.gas_used.length() + 1, largest.header.gas_limit.length());

    // The eight legacy transactions are 24 bytes shorter in block-body form. Counting that
    // encoding would admit all eight even though Etna's RLP strings put the block one byte over.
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
    assert!(matches!(
        abci::app::check_execution_size(&offered),
        Err(abci::app::Rejection::BlockSizeBound { bytes: 124_001, max: 124_000 })
    ));
    let full = engine.build_block(parent.parent.hash, attrs_for(&legacy)).await?;
    ensure!(
        full.transactions == offered.transactions[..LEGACY as usize - 1],
        "the EL must leave out only the last legacy transaction"
    );
    for block in [full, largest] {
        abci::app::check_execution_size(&block)?;
        rules::check_header(&block.header, &expected)?;
        assert_eq!(engine.new_payload(&block).await?, PayloadVerdict::Valid);
    }
    d.stop().await
}
