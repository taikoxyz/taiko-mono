//! Observe canonical reference reads and both uses of EIP-2935 on a disposable L1.
use std::sync::{Arc, Mutex};

use alloy::{
    rpc::{client::RpcClient, json_rpc::RequestPacket},
    sol_types::SolError,
    transports::TransportFut,
};
use alloy_consensus::Transaction;
use alloy_eips::{BlockId, BlockNumberOrTag, eip2935::HISTORY_STORAGE_ADDRESS};
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::{Provider, ProviderBuilder, RootProvider};
use alloy_rpc_types::TransactionRequest;
use anyhow::{Context, Result, ensure};
use lander::{PreparedBatch, tx::LandingReceipt};
use serde_json::{Value, json};
use test_harness::anvil_request;
use tower::{ServiceExt, service_fn};

use crate::{estimate::CallFrame, mined, support::ContractFixture};

alloy::sol! {
    error ReferenceBlockUnavailable();
}

// Record the phase at dispatch. A post-receipt lookup reusing the earlier
// pin must not be mistaken for a valid pre-send lookup.
#[derive(Default)]
pub(super) struct Reads {
    pub(super) receipt: Option<LandingReceipt>,
    calls: Vec<(bool, Value)>,
    pub(super) other_calls: Vec<(bool, Value)>,
    reference: Option<u64>,
    numbered: Vec<bool>,
}

impl Reads {
    pub(super) fn watch(&mut self, reference: u64) -> Result<()> {
        ensure!(self.numbered.is_empty(), "old reference queried before replacement");
        self.reference = Some(reference);
        Ok(())
    }

    fn record_numbered(&mut self, params: &str, post: bool) {
        if let Ok((BlockNumberOrTag::Number(number), _)) =
            serde_json::from_str::<(BlockNumberOrTag, bool)>(params) &&
            self.reference == Some(number)
        {
            self.numbered.push(post);
        }
    }

    pub(super) fn numbered_mask(&self, reference: u64) -> Result<u64> {
        ensure!(self.reference == Some(reference), "reference changed within step");
        let mut mask = 0;
        for &post in &self.numbered {
            mask |= phase(mask, post)?;
        }
        Ok(mask)
    }

    pub(super) async fn mask(
        &self,
        p: &RootProvider,
        reference: U256,
        checked_at: Option<u64>,
    ) -> Result<u64> {
        if self.calls.is_empty() {
            return Ok(0);
        }
        // Use the unobserved provider and canonical block numbers, independent
        // of the hash selectors used by RpcLandingSource.
        let canonical = async |height: u64| -> Result<B256> {
            let block = p.get_block_by_number(height.into()).await?.context("missing L1 block")?;
            ensure!(block.header.number == height, "wrong L1 block number");
            Ok(block.header.hash)
        };
        let before = canonical(checked_at.context("history lookup without a job")?).await?;
        let after = match self.receipt {
            Some(sent) => Some(canonical(sent.block_number).await?),
            None => None,
        };
        classify(&self.calls, reference, before, after)
    }
}

fn phase(mask: u64, post: bool) -> Result<u64> {
    let bit = if post { 2 } else { 1 };
    ensure!(bit > mask, "duplicate or out-of-order reference lookup");
    Ok(bit)
}

fn classify(
    calls: &[(bool, Value)],
    reference: U256,
    before: B256,
    after: Option<B256>,
) -> Result<u64> {
    let mut mask = 0;
    for (post, params) in calls {
        let bit = phase(mask, *post)?;
        let hash = if *post { after.context("history recheck without a receipt")? } else { before };
        let (call, pin): (TransactionRequest, BlockId) = serde_json::from_value(params.clone())?;
        ensure!(
            call.input.unique_input()?.map(Bytes::as_ref) ==
                Some(reference.to_be_bytes::<32>().as_slice()) &&
                pin == BlockId::hash_canonical(hash),
            "wrong history reference or L1 pin in phase {bit}"
        );
        mask |= bit;
    }
    Ok(mask)
}

// Only the runner's L1 source goes through this provider. Let every
// request reach the real RPC server, including batched eth_call reads.
pub(super) fn observe(p: &RootProvider) -> (RootProvider, Arc<Mutex<Reads>>) {
    let transport = p.client().transport().clone();
    let seen = Arc::new(Mutex::new(Reads::default()));
    let reads = seen.clone();
    let service = service_fn(move |packet: RequestPacket| -> TransportFut<'static> {
        for req in packet.requests() {
            if req.method() == "eth_getBlockByNumber" {
                let mut reads = reads.lock().unwrap();
                let post = reads.receipt.is_some();
                reads.record_numbered(req.params().unwrap().get(), post);
            } else if req.method() == "eth_call" {
                let params: Value = serde_json::from_str(req.params().unwrap().get()).unwrap();
                let mut reads = reads.lock().unwrap();
                let post = reads.receipt.is_some();
                if params[0]["to"] == json!(HISTORY_STORAGE_ADDRESS) {
                    reads.calls.push((post, params));
                } else {
                    reads.other_calls.push((post, params));
                }
            }
        }
        Box::pin(transport.clone().oneshot(packet))
    });
    let rpc = RpcClient::new(service, p.client().is_local());
    (ProviderBuilder::default().connect_client(rpc), seen)
}

#[test]
fn classifies_numbered_reads() -> Result<()> {
    let mut reads = Reads::default();
    let reference = r#"["0x2a",false]"#;
    reads.record_numbered(reference, false);
    assert!(reads.numbered_mask(42).is_err());
    reads.watch(41)?;
    reads.watch(42)?;
    reads.record_numbered(r#"["finalized",false]"#, false);
    reads.record_numbered(r#"["0x2b",false]"#, false);
    assert_eq!(reads.numbered_mask(42)?, 0);
    reads.record_numbered(reference, false);
    assert_eq!(reads.numbered_mask(42)?, 1);
    assert!(reads.watch(43).is_err());
    assert!(reads.numbered_mask(43).is_err());
    reads.record_numbered(reference, true);
    assert_eq!(reads.numbered_mask(42)?, 3);
    reads.record_numbered(reference, true);
    assert!(reads.numbered_mask(42).is_err());

    let mut recheck = Reads::default();
    recheck.watch(42)?;
    recheck.record_numbered(reference, true);
    assert_eq!(recheck.numbered_mask(42)?, 2);
    recheck.record_numbered(reference, false);
    assert!(recheck.numbered_mask(42).is_err());
    Ok(())
}

#[test]
fn classifies_history_pins() -> Result<()> {
    let number = U256::from(42);
    let before = B256::repeat_byte(1);
    let after = B256::repeat_byte(2);
    let call = |post, hash| {
        (
            post,
            json!([
                {"to": HISTORY_STORAGE_ADDRESS, "input": B256::from(number)},
                BlockId::hash_canonical(hash)
            ]),
        )
    };
    let pre = call(false, before);
    let post = call(true, after);
    let mask = |calls: &[(bool, Value)]| classify(calls, number, before, Some(after));
    assert_eq!(mask(&[])?, 0);
    assert_eq!(mask(&[pre.clone()])?, 1);
    assert_eq!(mask(&[post.clone()])?, 2);
    assert_eq!(mask(&[pre.clone(), post.clone()])?, 3);
    assert!(mask(&[pre.clone(), pre.clone()]).is_err());
    assert!(mask(&[post.clone(), pre.clone()]).is_err());
    assert!(mask(&[call(true, before)]).is_err());
    assert!(mask(&[call(false, after)]).is_err());
    assert!(classify(&[post], number, before, None).is_err());
    let mut wrong = pre.clone();
    wrong.1[0]["input"] = json!(B256::ZERO);
    assert!(mask(&[wrong]).is_err());
    let mut short = pre.clone();
    short.1[0]["input"] = json!("0x2a");
    assert!(mask(&[short]).is_err());
    let mut conflict = pre.clone();
    conflict.1[0]["data"] = json!(B256::ZERO);
    assert!(mask(&[conflict]).is_err());
    let mut unpinned = pre;
    unpinned.1[1]["requireCanonical"] = json!(false);
    assert!(mask(&[unpinned]).is_err());
    Ok(())
}

impl CallFrame {
    fn history(&self, batch: &PreparedBatch) -> Result<u64> {
        let mut count = 0;
        if self.to == Some(HISTORY_STORAGE_ADDRESS) {
            ensure!(
                self.input.as_ref().map(Bytes::as_ref) ==
                    Some(batch.input.l1ReferenceBlockNumber.to_be_bytes::<32>().as_slice()) &&
                    self.output.as_ref().map(Bytes::as_ref) ==
                        Some(batch.reference_hash.as_slice()) &&
                    self.error.is_none(),
                "history lookup does not match the proved reference"
            );
            count += 1;
        }
        for call in &self.calls {
            count += call.history(batch)?;
        }
        Ok(count)
    }
}

pub(super) async fn execution(
    f: &ContractFixture,
    sent: LandingReceipt,
    batch: &PreparedBatch,
    proof: &Bytes,
    gas: u64,
    sender: Address,
    nonce: u64,
) -> Result<(u64, u64)> {
    let (receipt, tx) = mined::evidence(f, sent.transaction_hash, batch, proof).await?;
    let block = f
        .anvil
        .provider
        .get_block_by_number(sent.block_number.into())
        .await?
        .context("missing receipt block")?;
    let slot = usize::try_from(receipt.transaction_index.context("missing receipt index")?)?;
    ensure!(
        receipt.block_hash == Some(block.header.hash) &&
            block.transactions.hashes().nth(slot) == Some(sent.transaction_hash) &&
            receipt.from == sender &&
            tx.inner.nonce() == nonce,
        "noncanonical landing or wrong sender nonce"
    );
    ensure!(
        receipt.status() == sent.success &&
            receipt.block_number == Some(sent.block_number) &&
            tx.inner.gas_limit() == gas,
        "receipt or estimate changed"
    );
    let root: CallFrame = anvil_request(
        &f.anvil.provider,
        "debug_traceTransaction",
        json!([sent.transaction_hash, {"tracer":"callTracer"}]),
    )
    .await?;
    ensure!(
        root.to == Some(f.inbox) && root.input.as_ref() == Some(tx.inner.input()),
        "unexpected root call"
    );
    let status = if sent.success {
        ensure!(root.error.is_none(), "failed trace with successful receipt");
        1
    } else if root.propagates_exhaustion() {
        3
    } else {
        ensure!(
            root.error.as_deref() == Some("execution reverted") &&
                root.output.as_ref().map(Bytes::as_ref) ==
                    Some(ReferenceBlockUnavailable::SELECTOR.as_slice()),
            "unexpected revert {:?} with output {:?}",
            root.error,
            root.output
        );
        2
    };
    println!("ETNA-GAS {gas} {} {status}", receipt.gas_used);
    Ok((root.history(batch)?, status))
}
