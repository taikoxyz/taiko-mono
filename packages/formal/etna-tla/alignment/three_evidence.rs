//! Observe competing landings at canonical L1 pins and in actual transaction order.
use alloy::{
    rpc::types::TransactionReceipt,
    sol_types::{SolCall, SolError, SolEvent},
};
use alloy_consensus::Transaction;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{Address, B256, Bytes, U256, aliases::U48};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{PreparedBatch, contracts::AlreadySettled};
use serde_json::json;
use test_harness::anvil_request;

use crate::{
    estimate::CallFrame,
    mined,
    support::{ContractFixture, contracts::IEtnaInbox, fixtures::FixtureChain},
};

alloy::sol! {
    function verifyProof(uint256 age, bytes32 statement, bytes calldata proof) external view;

    #[sol(rpc)]
    interface SignalService {
        struct Checkpoint { uint48 blockNumber; bytes32 blockHash; bytes32 stateRoot; }
        function getCheckpoint(uint48 height) external view returns (Checkpoint memory);
        event CheckpointSaved(uint48 indexed blockNumber, bytes32 blockHash, bytes32 stateRoot);
        error SS_CHECKPOINT_NOT_FOUND();
    }
}

#[test]
fn checks_record_identity() -> Result<()> {
    let el = B256::repeat_byte(1);
    let comet = B256::repeat_byte(2);
    let mut record = IEtnaInbox::Landing {
        parentHeight: Default::default(),
        generation: Default::default(),
        elHash: B256::ZERO,
        cometHash: B256::ZERO,
    };
    assert!(!present(&record, 3, 2, el, comet)?);
    assert!(present(&record, 0, 0, el, B256::ZERO).is_err());
    record.cometHash = comet;
    assert!(present(&record, 3, 2, el, comet).is_err());
    record.elHash = el;
    assert!(present(&record, 3, 2, el, comet).is_err());
    record.parentHeight = U48::from(2);
    assert!(present(&record, 3, 2, el, comet)?);
    assert!(present(&record, 3, 2, comet, el).is_err());
    record.generation = record.parentHeight;
    assert!(present(&record, 3, 2, el, comet).is_err());
    Ok(())
}

#[test]
fn checks_signal_record() -> Result<()> {
    let root = B256::repeat_byte(1);
    let mut record = SignalService::Checkpoint {
        blockNumber: U48::from(3),
        blockHash: B256::ZERO,
        stateRoot: root,
    };
    check_signal(&record, 3, root)?;
    assert!(check_signal(&record, 4, root).is_err());
    assert!(check_signal(&record, 3, B256::repeat_byte(2)).is_err());
    record.blockHash = B256::repeat_byte(3);
    assert!(check_signal(&record, 3, root).is_err());
    record.blockHash = B256::ZERO;
    record.stateRoot = B256::ZERO;
    assert!(check_signal(&record, 3, B256::ZERO).is_err());
    Ok(())
}

#[test]
fn checks_verifier_trace() -> Result<()> {
    let verifier = Address::repeat_byte(1);
    let statement = B256::repeat_byte(2);
    let proof = Bytes::from_static(&[3, 4]);
    let call = |age, statement, proof| {
        let input = verifyProofCall { age, statement, proof }.abi_encode();
        json!({"to": verifier, "input": Bytes::from(input)})
    };
    let valid = call(U256::ZERO, statement, proof.clone());
    let check = |value| -> Result<()> {
        let frame = serde_json::from_value(value)?;
        verify_trace(&frame, verifier, statement, &proof, true)
    };
    check(json!({"calls":[{"calls":[valid]}]}))?;
    assert!(check(json!({"calls":[valid, valid]})).is_err());
    for wrong in [
        call(U256::from(1), statement, proof.clone()),
        call(U256::ZERO, B256::ZERO, proof.clone()),
        call(U256::ZERO, statement, Bytes::new()),
    ] {
        assert!(check(json!({"calls":[wrong]})).is_err());
    }
    assert!(check(json!({"calls":[]})).is_err());
    for (output, valid) in [("0x560ff900", true), ("0x560ff90000", false), ("0x", false)] {
        let frame = serde_json::from_value(json!({"error":"execution reverted","output":output}))?;
        assert_eq!(verify_trace(&frame, verifier, statement, &proof, false).is_ok(), valid);
    }
    Ok(())
}

#[derive(Debug)]
pub(super) struct View {
    pub(super) block: u64,
    pub(super) hash: B256,
    pub(super) final_block: u64,
    pub(super) included: u64,
    pub(super) finalized: u64,
    pub(super) pending: u64,
    pub(super) records: u64,
    pub(super) final_records: u64,
    pub(super) signals: u64,
    pub(super) final_signals: u64,
    pub(super) parent3: u64,
    pub(super) parent4: u64,
}

pub(super) struct Snapshot {
    pub(super) block: u64,
    pub(super) hash: B256,
    pub(super) height: u64,
    pub(super) records: u64,
    pub(super) signals: u64,
    pub(super) parents: [u64; 5],
}

// Scan upwards. A record must extend the most recent written endpoint,
// which can differ from the parent of the proof used to land it.
fn present(
    record: &IEtnaInbox::Landing,
    height: usize,
    previous: u64,
    el: B256,
    comet: B256,
) -> Result<bool> {
    ensure!(record.generation.is_zero(), "unexpected generation at {height}");
    if record.elHash.is_zero() {
        ensure!(
            height != 0 && record.parentHeight.is_zero() && record.cometHash.is_zero(),
            "incomplete record at {height}"
        );
        return Ok(false);
    }
    ensure!(
        record.parentHeight.to::<u64>() == previous &&
            record.elHash == el &&
            record.cometHash == comet,
        "wrong parent or block identity at {height}"
    );
    Ok(true)
}

// Etna emits the full hash, but getCheckpoint exposes only the stored root.
fn check_signal(record: &SignalService::Checkpoint, height: usize, root: B256) -> Result<()> {
    ensure!(
        record.blockNumber.to::<usize>() == height &&
            record.blockHash.is_zero() &&
            !root.is_zero() &&
            record.stateRoot == root,
        "wrong SignalService checkpoint at {height}"
    );
    Ok(())
}

pub(super) async fn snapshot(
    f: &ContractFixture,
    chain: &FixtureChain,
    tag: BlockNumberOrTag,
) -> Result<Snapshot> {
    let p = &f.anvil.provider;
    let block = p.get_block_by_number(tag).await?.context("missing L1 block")?;
    let pin = BlockId::hash_canonical(block.header.hash);
    let inbox = IEtnaInbox::new(f.inbox, p);
    let last = inbox.lastCheckpoint().block(pin).call().await?;
    let service = SignalService::new(inbox.signalService().block(pin).call().await?, p);
    let mut state = Snapshot {
        block: block.header.number,
        hash: block.header.hash,
        height: 0,
        records: 0,
        signals: 0,
        parents: [0; 5],
    };
    for h in 0..=4 {
        let record = inbox.landings(U256::from(h)).block(pin).call().await?;
        let el = chain.headers[h].hash_slow();
        let comet = if h == 0 { B256::ZERO } else { chain.blocks[h - 1].comet_hash };
        let landed = present(&record, h, state.height, el, comet)?;
        let signal = match service.getCheckpoint(U48::from(h)).block(pin).call().await {
            Ok(saved) => {
                check_signal(&saved, h, chain.headers[h].state_root)?;
                true
            }
            Err(error)
                if error.as_revert_data().as_ref().map(Bytes::as_ref) ==
                    Some(SignalService::SS_CHECKPOINT_NOT_FOUND::SELECTOR.as_slice()) =>
            {
                false
            }
            Err(error) => return Err(error.into()),
        };
        ensure!(signal == landed, "Inbox and SignalService disagree at {h}");
        if h != 0 && signal {
            state.signals |= 1 << (h - 1);
        }
        if h != 0 && landed {
            state.parents[h] = record.parentHeight.to();
            state.records |= 1 << (h - 1);
            state.height = h as u64;
        }
    }
    ensure!(
        last.height.to::<u64>() == state.height &&
            last.blockHash == chain.headers[state.height as usize].hash_slow(),
        "checkpoint disagrees with records at L1 {}",
        state.block
    );
    Ok(state)
}

pub(super) async fn view(f: &ContractFixture, chain: &FixtureChain) -> Result<View> {
    ensure!(chain.headers.len() == 5 && chain.blocks.len() == 4, "expected four decided blocks");
    let latest = snapshot(f, chain, BlockNumberOrTag::Latest).await?;
    let finalized = snapshot(f, chain, BlockNumberOrTag::Finalized).await?;
    ensure!(
        finalized.block <= latest.block &&
            finalized.records == latest.records & ((1 << finalized.height) - 1),
        "finalized landings are not a prefix of the canonical chain"
    );
    let pending = IEtnaInbox::new(f.inbox, &f.anvil.provider)
        .lastCheckpoint()
        .block(BlockNumberOrTag::Pending.into())
        .call()
        .await?;
    let height = pending.height.to::<u64>();
    ensure!(
        height >= latest.height &&
            height <= 4 &&
            pending.blockHash == chain.headers[height as usize].hash_slow(),
        "unexpected pending checkpoint"
    );
    Ok(View {
        block: latest.block,
        hash: latest.hash,
        final_block: finalized.block,
        included: latest.height,
        finalized: finalized.height,
        pending: height,
        records: latest.records,
        final_records: finalized.records,
        signals: latest.signals,
        final_signals: finalized.signals,
        parent3: latest.parents[3],
        parent4: latest.parents[4],
    })
}

fn verify_trace(
    root: &CallFrame,
    verifier: Address,
    statement: B256,
    proof: &Bytes,
    success: bool,
) -> Result<()> {
    if success {
        ensure!(root.error.is_none(), "successful receipt with failed trace");
    } else {
        ensure!(
            root.error.as_deref() == Some("execution reverted") &&
                root.output.as_ref().map(Bytes::as_ref) ==
                    Some(AlreadySettled::SELECTOR.as_slice()),
            "expected an exact AlreadySettled revert"
        );
    }
    let expected =
        verifyProofCall { age: U256::ZERO, statement, proof: proof.clone() }.abi_encode();
    let mut calls = vec![root];
    let mut count = 0;
    while let Some(frame) = calls.pop() {
        if frame.to == Some(verifier) {
            ensure!(
                frame.error.is_none() &&
                    frame.input.as_ref().map(Bytes::as_ref) == Some(expected.as_slice()),
                "verifier rejected or received different input"
            );
            count += 1;
        }
        calls.extend(&frame.calls);
    }
    ensure!(count == usize::from(success), "unexpected verifier call count {count}");
    Ok(())
}

fn event<E: SolEvent>(receipt: &TransactionReceipt, emitter: Address) -> Result<(E, u64)> {
    let mut logs = receipt.logs().iter().filter(|log| log.topic0() == Some(&E::SIGNATURE_HASH));
    let log = logs.next().with_context(|| format!("missing {}", E::SIGNATURE))?;
    ensure!(
        logs.next().is_none() &&
            !log.removed &&
            log.address() == emitter &&
            log.transaction_hash == Some(receipt.transaction_hash) &&
            log.block_hash == receipt.block_hash &&
            log.block_number == receipt.block_number &&
            log.transaction_index == receipt.transaction_index,
        "duplicate or misplaced {}",
        E::SIGNATURE
    );
    Ok((log.log_decode_validate::<E>()?.inner.data, log.log_index.context("missing log index")?))
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn receipt(
    f: &ContractFixture,
    batch: &PreparedBatch,
    proof: &Bytes,
    sender: Address,
    nonce: u64,
    hash: B256,
    block: u64,
    index: u64,
    gas: Option<u64>,
) -> Result<u64> {
    let p = &f.anvil.provider;
    let (receipt, tx) = mined::evidence(f, hash, batch, proof).await?;
    let canonical = p.get_block_by_number(block.into()).await?.context("missing landing block")?;
    ensure!(
        canonical.header.number == block &&
            receipt.block_number == Some(block) &&
            receipt.block_hash == Some(canonical.header.hash) &&
            receipt.transaction_index == Some(index) &&
            canonical.transactions.hashes().nth(usize::try_from(index)?) == Some(hash) &&
            receipt.from == sender &&
            tx.inner.nonce() == nonce &&
            gas.is_none_or(|limit| tx.inner.gas_limit() == limit),
        "landing block, index, sender, nonce or gas mismatch"
    );
    let root: CallFrame =
        anvil_request(p, "debug_traceTransaction", json!([hash, {"tracer":"callTracer"}])).await?;
    ensure!(
        root.to == Some(f.inbox) && root.input.as_ref() == Some(tx.inner.input()),
        "trace does not match the landing"
    );
    verify_trace(&root, f.verifier, batch.statement_hash, proof, receipt.status())?;
    if !receipt.status() {
        ensure!(receipt.logs().is_empty(), "reverted landing emitted logs");
        return Ok(0);
    }

    let pin = BlockId::hash_canonical(canonical.header.hash);
    let inbox = IEtnaInbox::new(f.inbox, p);
    let service = inbox.signalService().block(pin).call().await?;
    let (signal, signal_index) = event::<SignalService::CheckpointSaved>(&receipt, service)?;
    let (event, landed_index) = event::<IEtnaInbox::Landed>(&receipt, f.inbox)?;
    ensure!(
        signal_index < landed_index &&
            signal.blockNumber.to::<u64>() == batch.last_height() &&
            signal.blockHash == batch.input.lastBlockHash &&
            signal.stateRoot == batch.input.lastStateRoot,
        "CheckpointSaved event does not match the publication"
    );
    let saved = inbox.landings(batch.input.lastHeight).block(pin).call().await?;
    ensure!(
        event.parentHeight == batch.input.parentHeight &&
            event.lastHeight == batch.input.lastHeight &&
            event.parentHeight <= event.checkpointHeight &&
            event.checkpointHeight < event.lastHeight &&
            event.checkpointHeight == U256::from(saved.parentHeight.to::<u64>()) &&
            saved.elHash == batch.input.lastBlockHash &&
            saved.cometHash == batch.input.lastCometHash &&
            saved.generation.is_zero(),
        "Landed event and saved endpoint disagree"
    );
    Ok(1 + event.checkpointHeight.to::<u64>())
}

// The local RpcLandingSource reads both the checkpoint and the record
// at its height. Each observed pair must use this event's mined L1 hash.
// The dispatch phase distinguishes an immediate paid recheck from a
// fresh poll, even when both read the same L1 block.
pub(super) fn checkpoint_reads(
    calls: Vec<(bool, serde_json::Value)>,
    inbox: Address,
    hash: B256,
    height: u64,
) -> Result<u64> {
    use alloy_rpc_types::TransactionRequest;

    let checkpoint = IEtnaInbox::lastCheckpointCall {}.abi_encode();
    let record = IEtnaInbox::landingsCall { _height: U256::from(height) }.abi_encode();
    let mut pair = [None; 2];
    for (post, params) in calls {
        let (call, pin): (TransactionRequest, BlockId) = serde_json::from_value(params)?;
        let Some(input) = call.input.unique_input()? else { continue };
        let (slot, expected) = if input.starts_with(&IEtnaInbox::lastCheckpointCall::SELECTOR) {
            (0, &checkpoint)
        } else if input.starts_with(&IEtnaInbox::landingsCall::SELECTOR) {
            (1, &record)
        } else {
            continue;
        };
        ensure!(
            call.to == Some(inbox.into()) &&
                pin == BlockId::hash_canonical(hash) &&
                input.as_ref() == expected.as_slice() &&
                pair[slot].replace(post).is_none(),
            "wrong or duplicate checkpoint read"
        );
    }
    match pair {
        [None, None] => Ok(0),
        [Some(a), Some(b)] if a == b => Ok(1 + u64::from(a)),
        _ => anyhow::bail!("partial checkpoint read or mixed receipt phases"),
    }
}

#[test]
fn checks_checkpoint_pins() -> Result<()> {
    let inbox = Address::repeat_byte(1);
    let hash = B256::repeat_byte(2);
    let pin = BlockId::hash_canonical(hash);
    let call = |data: Vec<u8>, at: BlockId| json!([{"to":inbox,"input":Bytes::from(data)},at]);
    let checkpoint = call(IEtnaInbox::lastCheckpointCall {}.abi_encode(), pin);
    let landing =
        |h, at| call(IEtnaInbox::landingsCall { _height: U256::from(h) }.abi_encode(), at);
    let slot = landing(4, pin);
    let classify = |calls| checkpoint_reads(calls, inbox, hash, 4);
    assert_eq!(classify(vec![])?, 0);
    for post in [false, true] {
        assert_eq!(
            classify(vec![(post, checkpoint.clone()), (post, slot.clone())])?,
            1 + u64::from(post)
        );
    }
    for bad in [
        vec![(false, checkpoint.clone())],
        vec![(false, slot.clone())],
        vec![(false, checkpoint.clone()), (true, slot.clone())],
        vec![(true, checkpoint.clone()), (true, slot.clone()), (true, slot)],
        vec![(true, checkpoint.clone()), (true, landing(3, pin))],
        vec![(true, checkpoint.clone()), (true, landing(4, BlockId::hash_canonical(B256::ZERO)))],
        vec![(true, checkpoint), (true, landing(4, BlockNumberOrTag::Latest.into()))],
    ] {
        assert!(classify(bad).is_err());
    }
    Ok(())
}
