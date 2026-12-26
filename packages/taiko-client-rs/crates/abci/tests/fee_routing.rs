//! Real EL acceptance: missing custom genesis and incorrect fee recipients must fail.
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{Address, U256};
use alloy_provider::Provider;
use anyhow::Context;
use std::time::Duration;
use test_harness::{Devnet, DevnetSpec, dev_signer, wait_until};

/// Covers the fixture deployment, including Amsterdam code deposit state gas.
const FIXTURE_GAS_LIMIT: u64 = 2_000_000;

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn fee_routing_on_the_custom_genesis() -> anyhow::Result<()> {
    let devnet = Devnet::start(DevnetSpec::default()).await?;
    fee_paths(&devnet).await?;
    devnet.stop().await
}

use alloy::{
    consensus::{SignableTransaction, TxEip1559, TxEip7702, TxEnvelope},
    rpc::types::{TransactionReceipt, TransactionRequest},
    signers::{SignerSync, local::PrivateKeySigner},
};
use alloy_eips::{
    eip2718::Encodable2718, eip2935::HISTORY_STORAGE_ADDRESS, eip4788::BEACON_ROOTS_ADDRESS,
    eip7702::Authorization,
};
use alloy_primitives::{Bytes, TxKind, keccak256};
use alloy_provider::RootProvider;
use serde_json::{Value, json};

fn selector(signature: &str) -> Bytes {
    Bytes::copy_from_slice(&keccak256(signature)[..4])
}

async fn send(
    l2: &RootProvider,
    to: TxKind,
    input: Bytes,
    value: U256,
) -> anyhow::Result<TransactionReceipt> {
    let signer = dev_signer();
    let tx = TxEip1559 {
        chain_id: l2.get_chain_id().await?,
        nonce: l2.get_transaction_count(signer.address()).await?,
        gas_limit: FIXTURE_GAS_LIMIT,
        max_fee_per_gas: 10_000_000_000,
        max_priority_fee_per_gas: 1_000_000_000,
        to,
        input,
        value,
        ..Default::default()
    };
    let signature = signer.sign_hash_sync(&tx.signature_hash())?;
    submit(l2, TxEnvelope::Eip1559(tx.into_signed(signature))).await
}
async fn submit(l2: &RootProvider, tx: TxEnvelope) -> anyhow::Result<TransactionReceipt> {
    let hash = *l2.send_raw_transaction(&tx.encoded_2718()).await?.tx_hash();
    wait_until(
        "fee fixture receipt",
        Duration::from_secs(60),
        Duration::from_millis(100),
        || async { Ok(l2.get_transaction_receipt(hash).await?) },
    )
    .await
}

/// Check charges against balance changes in the transaction block and return its header gas used.
async fn check_fees(
    d: &Devnet,
    receipt: &TransactionReceipt,
    movements: Movements,
) -> anyhow::Result<u64> {
    let l2 = d.l2_provider(0);
    let height = receipt.block_number.context("receipt height")?;
    d.wait_for_height(0, height, Duration::from_secs(30)).await?;
    let block = l2.get_block_by_number(BlockNumberOrTag::Number(height)).await?.context("block")?;
    let h = &block.header;
    assert_eq!(block.transactions.len(), 1);
    assert_eq!(receipt.inner.cumulative_gas_used(), receipt.gas_used);
    let before = BlockId::number(height - 1);
    let after = BlockId::number(height);
    let base = U256::from(h.base_fee_per_gas.unwrap()) * U256::from(receipt.gas_used);
    let tips = U256::from(receipt.effective_gas_price - u128::from(h.base_fee_per_gas.unwrap())) *
        U256::from(receipt.gas_used);
    let proposer = h.beneficiary;
    assert_eq!(proposer, d.keys()[0].pubkey().address());
    assert_eq!(
        l2.get_balance(proposer).block_id(after).await? -
            l2.get_balance(proposer).block_id(before).await? -
            movements.proposer_transfer -
            movements.forced_credit,
        base + tips
    );
    assert_eq!(
        l2.get_balance(dev_signer().address()).block_id(before).await? -
            l2.get_balance(dev_signer().address()).block_id(after).await?,
        base + tips + movements.sent_value
    );
    let root = l2
        .call(
            TransactionRequest::default()
                .to(BEACON_ROOTS_ADDRESS)
                .input(Bytes::copy_from_slice(&U256::from(h.timestamp).to_be_bytes::<32>()).into()),
        )
        .block(after)
        .await?;
    assert_eq!(root.len(), 32, "missing roots code cannot pass with empty return data");
    let anchor = test_harness::extra_data_of(&l2, height).await?.anchor;
    let l1 =
        d.l1().get_block_by_number(BlockNumberOrTag::Number(anchor)).await?.context("L1 anchor")?;
    assert_eq!(root.as_ref(), l1.header.state_root.as_slice());
    assert_eq!(h.parent_beacon_block_root, Some(l1.header.state_root));
    // The envelope authenticates this root; carry forward its most recent witness.
    let mut witness_height = height;
    loop {
        let envelope = d.cmt(0).envelope(witness_height).await?;
        if let Some(witness) = envelope.anchor {
            assert_eq!(witness.l1_header.state_root(), l1.header.state_root);
            break;
        }
        assert!(witness_height > 1);
        witness_height -= 1;
    }
    let history = l2
        .call(
            TransactionRequest::default()
                .to(HISTORY_STORAGE_ADDRESS)
                .input(Bytes::copy_from_slice(&U256::from(height - 1).to_be_bytes::<32>()).into()),
        )
        .block(after)
        .await?;
    assert_eq!(history.as_ref(), h.parent_hash.as_slice());
    eprintln!(
        "fee case passed in L2 block {height}: block_gas={} charged={}",
        h.gas_used, receipt.gas_used
    );
    Ok(h.gas_used)
}
#[derive(Default)]
struct Movements {
    forced_credit: U256,
    proposer_transfer: U256,
    sent_value: U256,
}

/// Transfers, creation, a revert, the SSTORE refund, the calldata floor, EIP-7702 and Ether
/// force-sent to the beneficiary.
async fn fee_paths(d: &Devnet) -> anyhow::Result<()> {
    let l2 = d.l2_provider(0);
    let value = U256::from(12345);
    let recipient = Address::repeat_byte(0x92);
    let paid = send(&l2, recipient.into(), Bytes::new(), value).await?;
    assert!(paid.status());
    let state_gas = 120 * 1_530;
    assert_eq!(paid.gas_used, 21_000 + state_gas, "transfer to a new account");
    let paid_gas =
        check_fees(d, &paid, Movements { sent_value: value, ..Default::default() }).await?;
    assert_eq!(paid_gas, state_gas, "account creation dominates execution");
    assert_eq!(
        l2.get_balance(recipient).block_id(BlockId::number(paid.block_number.unwrap())).await?,
        value
    );
    let artifact: Value =
        serde_json::from_str(include_str!("../../test-harness/contracts/FeeRoutingFixture.json"))?;
    let deployed = send(
        &l2,
        TxKind::Create,
        artifact["bytecode"]["object"].as_str().context("creation bytecode")?.parse()?,
        U256::ZERO,
    )
    .await?;
    assert!(deployed.status());
    check_fees(d, &deployed, Movements::default()).await?;
    let fixture = deployed.contract_address.context("fixture address")?;
    let proposer_paid =
        send(&l2, d.keys()[0].pubkey().address().into(), Bytes::new(), value).await?;
    assert_eq!(proposer_paid.gas_used, 21_000, "transfer to an existing account");
    check_fees(
        d,
        &proposer_paid,
        Movements { sent_value: value, proposer_transfer: value, ..Default::default() },
    )
    .await?;
    let reverted = send(&l2, fixture.into(), selector("fail()"), U256::ZERO).await?;
    assert!(!reverted.status());
    assert!(reverted.gas_used > 15_000);
    check_fees(d, &reverted, Movements::default()).await?;
    let set = send(&l2, fixture.into(), selector("set()"), U256::ZERO).await?;
    assert!(set.status());
    let set_gas = check_fees(d, &set, Movements::default()).await?;
    assert_eq!(set_gas, 64 * 1_530, "one fresh storage slot");
    assert_eq!(
        l2.get_storage_at(fixture, U256::ZERO)
            .block_id(BlockId::number(set.block_number.unwrap()))
            .await?,
        U256::from(1)
    );
    let clear = send(&l2, fixture.into(), selector("clear()"), U256::ZERO).await?;
    assert!(clear.status());
    let clear_gas = check_fees(d, &clear, Movements::default()).await?;
    assert_eq!(
        l2.get_storage_at(fixture, U256::ZERO)
            .block_id(BlockId::number(clear.block_number.unwrap()))
            .await?,
        U256::ZERO
    );
    let before_refund = execution_gas(&l2, clear.transaction_hash).await?;
    assert_eq!(clear_gas, before_refund, "refunds reduce fees only");
    assert_eq!(
        before_refund - clear.gas_used,
        before_refund / 5,
        "the Amsterdam SSTORE clear refund reaches the one-fifth cap"
    );
    let calldata = Bytes::from(vec![0xff; 1024]);
    let floor = send(&l2, fixture.into(), calldata.clone(), U256::ZERO).await?;
    assert!(floor.status());
    let block_gas = check_fees(d, &floor, Movements::default()).await?;
    // EIP-2780 charges 15,000 for a zero-value call. EIP-7976 prices the floor per byte.
    let intrinsic = 15_000 + 16 * calldata.len() as u64;
    let floor_gas = 15_000 + 64 * calldata.len() as u64;
    assert_eq!(floor.gas_used, floor_gas);
    assert_eq!(block_gas, floor_gas);
    let ordinary = execution_gas(&l2, floor.transaction_hash).await?;
    assert!(ordinary >= intrinsic && floor.gas_used > ordinary);
    let authority: PrivateKeySigner =
        "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d".parse()?;
    assert!(l2.get_code_at(authority.address()).await?.is_empty());
    let authorization = Authorization {
        chain_id: U256::from(l2.get_chain_id().await?),
        address: fixture,
        nonce: l2.get_transaction_count(authority.address()).await?,
    };
    let signature = authority.sign_hash_sync(&authorization.signature_hash())?;
    let tx = TxEip7702 {
        chain_id: l2.get_chain_id().await?,
        nonce: l2.get_transaction_count(dev_signer().address()).await?,
        gas_limit: FIXTURE_GAS_LIMIT,
        max_fee_per_gas: 10_000_000_000,
        max_priority_fee_per_gas: 1_000_000_000,
        to: authority.address(),
        input: selector("increment()"),
        authorization_list: vec![authorization.into_signed(signature)],
        ..Default::default()
    };
    let signature = dev_signer().sign_hash_sync(&tx.signature_hash())?;
    let delegated = submit(&l2, TxEnvelope::Eip7702(tx.into_signed(signature))).await?;
    assert!(delegated.status());
    check_fees(d, &delegated, Movements::default()).await?;
    let mut delegation = vec![0xef, 0x01, 0x00];
    delegation.extend_from_slice(fixture.as_slice());
    assert_eq!(l2.get_code_at(authority.address()).await?.as_ref(), delegation);
    assert_eq!(
        l2.get_storage_at(authority.address(), U256::ZERO).await?,
        U256::from(1),
        "delegated execution must change the authority's storage"
    );
    let mut force_input = selector("forceCredit(address)").to_vec();
    force_input.extend_from_slice(
        &U256::from_be_slice(d.keys()[0].pubkey().address().as_slice()).to_be_bytes::<32>(),
    );
    let forced = send(&l2, fixture.into(), force_input.into(), value).await?;
    assert!(forced.status());
    check_fees(
        d,
        &forced,
        Movements { sent_value: value, forced_credit: value, ..Default::default() },
    )
    .await?;
    Ok(())
}

/// Intrinsic plus execution gas, independent of the receipt's refund and floor.
async fn execution_gas(l2: &RootProvider, hash: alloy_primitives::B256) -> anyhow::Result<u64> {
    let trace: Value = l2.raw_request("debug_traceTransaction".into(), json!([hash, {}])).await?;
    let last =
        trace["structLogs"].as_array().context("opcode trace")?.last().context("last opcode")?;
    let gas = last["gas"].as_u64().context("trace gas")?;
    let cost = last["gasCost"].as_u64().context("trace gas cost")?;
    Ok(FIXTURE_GAS_LIMIT - gas + cost)
}
