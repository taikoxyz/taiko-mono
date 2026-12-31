use std::{sync::Arc, time::Duration};

use alethia_reth_consensus::validation::ANCHOR_V4_SELECTOR;
use alloy_consensus::{
    EthereumTypedTransaction, TxEip1559, TxEnvelope, transaction::SignableTransaction,
};
use alloy_eips::{Encodable2718, eip2930::AccessList};
use alloy_primitives::{Address, B256, Bytes, Signature, U256};
use alloy_rpc_types_engine::ExecutionPayloadV1;
use alloy_signer::SignerSync;
use alloy_signer_local::PrivateKeySigner;
use protocol::{FixedKSigner, codec::ZlibTxListCodec};

use crate::{
    cache::{EnvelopeCache, SharedPreconfState},
    codec::{MAX_COMPRESSED_TX_LIST_BYTES, WhitelistExecutionPayloadEnvelope},
    error::WhitelistPreconfirmationDriverError,
};

use super::{
    cache_import::{
        CachedImportDisposition, classify_cached_import_error, driver_payload_from_envelope,
    },
    ingress::{IngressSource, is_stale_at_confirmed_tip, store_admitted_envelope},
    should_enable_preconf_imports,
    validation::{normalize_unsafe_payload_envelope, validate_execution_payload_for_preconf},
};

const TEST_CHAIN_ID: u64 = 167;
const NON_GOLDEN_SIGNER_PRIVATE_KEY: &str =
    "0x0000000000000000000000000000000000000000000000000000000000000001";

#[test]
fn stale_envelope_requires_written_confirmed_tip() {
    assert!(!is_stale_at_confirmed_tip(1, None));
    assert!(is_stale_at_confirmed_tip(7, Some(7)));
    assert!(is_stale_at_confirmed_tip(6, Some(7)));
    assert!(!is_stale_at_confirmed_tip(8, Some(7)));
}

fn sample_execution_payload_with_transactions(
    transactions: Vec<Bytes>,
) -> WhitelistExecutionPayloadEnvelope {
    let mut envelope = crate::codec::tests::sample_envelope();
    envelope.execution_payload.extra_data = Bytes::from_static(&[0, 0, 0, 0, 0, 0, 1]);
    envelope.execution_payload.transactions = transactions;
    envelope
}

fn envelope_with_parent(
    block_hash: B256,
    parent_hash: B256,
    end_of_sequencing: bool,
) -> Arc<WhitelistExecutionPayloadEnvelope> {
    let mut envelope = sample_execution_payload_with_transactions(vec![Bytes::from_static(&[1])]);
    envelope.execution_payload.block_hash = block_hash;
    envelope.execution_payload.parent_hash = parent_hash;
    envelope.end_of_sequencing = Some(end_of_sequencing);
    Arc::new(envelope)
}

#[tokio::test]
async fn response_preserves_cached_payload_and_stays_pending_only() {
    let mut cache = EnvelopeCache::with_capacity(4);
    let state = SharedPreconfState::new(0);
    let cached_hash = B256::from([0xa1u8; 32]);
    let payload_parent = B256::from([0xb1u8; 32]);

    let payload = envelope_with_parent(cached_hash, payload_parent, false);
    store_admitted_envelope(&mut cache, &state, payload, IngressSource::Payload, None).await;
    let response = envelope_with_parent(cached_hash, B256::from([0xb2u8; 32]), true);
    store_admitted_envelope(&mut cache, &state, response, IngressSource::Response, Some(9)).await;

    assert_eq!(cache.get(&cached_hash).unwrap().execution_payload.parent_hash, payload_parent);
    let recent = state.get_recent(&cached_hash).await.unwrap();
    assert_eq!(recent.execution_payload.parent_hash, payload_parent);
    assert_eq!(state.end_of_sequencing_for_epoch(9).await, None);

    let new_hash = B256::from([0xa2u8; 32]);
    let response = envelope_with_parent(new_hash, payload_parent, false);
    store_admitted_envelope(&mut cache, &state, response, IngressSource::Response, None).await;

    assert!(cache.get(&new_hash).is_some());
    assert!(state.get_recent(&new_hash).await.is_none());
}

#[tokio::test]
async fn later_response_replaces_pending_response_with_wrong_parent() {
    let mut cache = EnvelopeCache::with_capacity(4);
    let state = SharedPreconfState::new(0);
    let hash = B256::from([0xa4u8; 32]);
    let parent = B256::from([0xb5u8; 32]);

    let first = envelope_with_parent(hash, B256::from([0xb6u8; 32]), false);
    store_admitted_envelope(&mut cache, &state, first, IngressSource::Response, None).await;
    let corrected = envelope_with_parent(hash, parent, true);
    store_admitted_envelope(&mut cache, &state, corrected, IngressSource::Response, Some(9)).await;

    assert_eq!(cache.get(&hash).unwrap().execution_payload.parent_hash, parent);
    assert!(state.get_recent(&hash).await.is_none());
    assert_eq!(state.end_of_sequencing_for_epoch(9).await, None);
}

#[tokio::test]
async fn later_response_does_not_replace_a_response_that_matches_its_hash() {
    let mut cache = EnvelopeCache::with_capacity(4);
    let state = SharedPreconfState::new(0);
    let block = Arc::new(crate::payload::tests::mainnet_response());
    let mut altered = (*block).clone();
    altered.execution_payload.gas_limit += 1;

    for response in [Arc::new(altered.clone()), block.clone(), Arc::new(altered)] {
        store_admitted_envelope(&mut cache, &state, response, IngressSource::Response, None).await;
    }

    assert_eq!(cache.get(&block.execution_payload.block_hash), Some(&block));
}

#[tokio::test]
async fn only_a_payload_sets_the_forced_inclusion_flag() {
    let block = crate::payload::tests::mainnet_response();
    let mut flagged = block.clone();
    flagged.is_forced_inclusion = Some(true);

    for (envelopes, source, expected) in [
        ([&flagged, &block], IngressSource::Response, false),
        ([&block, &flagged], IngressSource::Response, false),
        ([&block, &flagged], IngressSource::Payload, true),
    ] {
        let mut cache = EnvelopeCache::with_capacity(4);
        let state = SharedPreconfState::new(0);
        for envelope in envelopes {
            let envelope = Arc::new(envelope.clone());
            store_admitted_envelope(&mut cache, &state, envelope, source, None).await;
        }

        let cached = cache.get(&block.execution_payload.block_hash).unwrap();
        let payload = driver_payload_from_envelope(cached).unwrap();
        assert_eq!(payload.l1_origin.unwrap().is_forced_inclusion, expected);
    }
}

#[tokio::test]
async fn payload_replaces_cached_response_and_marks_end_of_sequencing() {
    let mut cache = EnvelopeCache::with_capacity(4);
    let state = SharedPreconfState::new(0);
    let hash = B256::from([0xa3u8; 32]);
    let payload_parent = B256::from([0xb3u8; 32]);

    let response = envelope_with_parent(hash, B256::from([0xb4u8; 32]), false);
    store_admitted_envelope(&mut cache, &state, response, IngressSource::Response, None).await;
    let payload = envelope_with_parent(hash, payload_parent, true);
    store_admitted_envelope(&mut cache, &state, payload, IngressSource::Payload, Some(9)).await;
    let later = envelope_with_parent(hash, B256::from([0xb7u8; 32]), false);
    store_admitted_envelope(&mut cache, &state, later, IngressSource::Response, None).await;

    assert_eq!(cache.get(&hash).unwrap().execution_payload.parent_hash, payload_parent);
    let recent = state.get_recent(&hash).await.unwrap();
    assert_eq!(recent.execution_payload.parent_hash, payload_parent);
    assert_eq!(state.end_of_sequencing_for_epoch(9).await, Some(hash));
    assert_eq!(state.end_of_sequencing_for_epoch(10).await, None);
}

fn compress(data: &[u8]) -> Bytes {
    let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
    std::io::Write::write_all(&mut encoder, data).expect("zlib write");
    Bytes::from(encoder.finish().expect("zlib finish"))
}

fn sample_anchor_address() -> Address {
    Address::from([0x77u8; 20])
}

fn encode_compressed_tx_list(transactions: Vec<Vec<u8>>) -> Bytes {
    Bytes::from(
        ZlibTxListCodec::new(MAX_COMPRESSED_TX_LIST_BYTES)
            .encode(&transactions)
            .expect("encode compressed tx list"),
    )
}

/// A transactions list with one anchor-shaped transaction signed by `sign`.
fn anchor_tx_list(
    recipient: Address,
    selector: [u8; 4],
    sign: impl Fn(B256) -> Signature,
) -> Bytes {
    let tx = TxEip1559 {
        chain_id: TEST_CHAIN_ID,
        nonce: 0,
        max_fee_per_gas: 1_000_000_000,
        max_priority_fee_per_gas: 0,
        gas_limit: 210_000,
        to: alloy_primitives::TxKind::Call(recipient),
        value: U256::ZERO,
        access_list: AccessList::default(),
        input: Bytes::from(selector.to_vec()),
    };

    let signature = sign(tx.signature_hash());
    let envelope = TxEnvelope::new_unhashed(EthereumTypedTransaction::Eip1559(tx), signature);
    encode_compressed_tx_list(vec![envelope.encoded_2718()])
}

fn golden_touch_signature(hash: B256) -> Signature {
    let signer = FixedKSigner::golden_touch().expect("golden touch signer");
    signer.sign_with_predefined_k(&hash.0).expect("sign anchor transaction").signature
}

/// A payload that passes validation.
fn valid_payload() -> ExecutionPayloadV1 {
    let transactions =
        anchor_tx_list(sample_anchor_address(), *ANCHOR_V4_SELECTOR, golden_touch_signature);
    sample_execution_payload_with_transactions(vec![transactions]).execution_payload
}

fn validate(payload: &ExecutionPayloadV1) -> crate::Result<()> {
    validate_execution_payload_for_preconf(payload, TEST_CHAIN_ID, sample_anchor_address())
}

/// Requires an `InvalidPayload` error whose message contains `expected`.
fn assert_rejected(case: &str, payload: &ExecutionPayloadV1, expected: &str) {
    let result = validate(payload);
    assert!(
        matches!(&result, Err(WhitelistPreconfirmationDriverError::InvalidPayload(msg))
            if msg.contains(expected)),
        "{case}: expected {expected:?}, got {result:?}"
    );
}

#[test]
fn classifies_cached_import_errors() {
    use CachedImportDisposition::{Defer, Drop, Propagate};
    use alloy_provider::transport::{TransportError, TransportErrorKind};
    use alloy_rpc_types_engine::INVALID_PAYLOAD_ATTRIBUTES_ERROR;
    use driver::{DriverError, sync::error::EngineSubmissionError};

    let expected = B256::from([0x11; 32]);
    let actual = B256::from([0x22; 32]);
    let injection_failed =
        |source| DriverError::PreconfInjectionFailed { block_number: 42, source }.into();
    let engine_failed =
        |err: TransportError| injection_failed(EngineSubmissionError::Rpc(err.into()));
    let engine_answered = |code: i64| {
        let answer = serde_json::json!({ "code": code, "message": "error" });
        engine_failed(TransportError::ErrorResp(serde_json::from_value(answer).unwrap()))
    };

    for (err, disposition) in [
        (WhitelistPreconfirmationDriverError::InvalidPayload("bad payload".to_string()), Drop),
        (WhitelistPreconfirmationDriverError::InvalidSignature("bad signature".to_string()), Drop),
        (WhitelistPreconfirmationDriverError::MissingInsertedBlock(42), Propagate),
        (DriverError::EngineSyncing(42).into(), Defer),
        (DriverError::PreconfParentMismatch { block_number: 42, expected, actual }.into(), Defer),
        (DriverError::PreconfEnqueueTimeout { waited: Duration::from_secs(1) }.into(), Defer),
        (DriverError::PreconfResponseTimeout { waited: Duration::from_secs(12) }.into(), Defer),
        (injection_failed(EngineSubmissionError::InvalidBlock(42, "invalid".to_string())), Drop),
        (
            injection_failed(EngineSubmissionError::PayloadBlockHashMismatch {
                block_number: 42,
                expected,
                actual,
            }),
            Drop,
        ),
        (injection_failed(EngineSubmissionError::MissingPayloadId), Defer),
        (engine_answered(INVALID_PAYLOAD_ATTRIBUTES_ERROR.into()), Drop),
        (engine_answered(-32603), Propagate),
        (engine_failed(TransportErrorKind::backend_gone()), Propagate),
    ] {
        assert_eq!(classify_cached_import_error(&err), disposition, "{err:?}");
    }
}

#[test]
fn validate_payload_accepts_extra_data_percentage_boundaries() {
    let mut payload = valid_payload();
    for percentage in [0, 100] {
        payload.extra_data = Bytes::copy_from_slice(&[percentage, 0, 0, 0, 0, 0, 1]);
        validate(&payload).expect("valid base fee sharing percentage must be accepted");
    }
}

#[test]
fn validate_payload_rejects_zero_fields() {
    let valid = valid_payload();
    for (payload, expected) in [
        (ExecutionPayloadV1 { timestamp: 0, ..valid.clone() }, "non-zero timestamp is required"),
        (
            ExecutionPayloadV1 { fee_recipient: Address::ZERO, ..valid.clone() },
            "empty L2 fee recipient",
        ),
        (ExecutionPayloadV1 { gas_limit: 0, ..valid.clone() }, "non-zero gas limit is required"),
        (
            ExecutionPayloadV1 { base_fee_per_gas: U256::ZERO, ..valid },
            "non-zero base fee per gas is required",
        ),
    ] {
        assert_rejected("zero field", &payload, expected);
    }
}

#[test]
fn validate_payload_rejects_base_fee_above_64_bits() {
    let mut payload = valid_payload();
    payload.base_fee_per_gas = U256::from(u64::MAX);
    validate(&payload).expect("the largest base fee of a header must be accepted");

    for base_fee in [U256::from(u64::MAX) + U256::from(1), U256::MAX] {
        payload.base_fee_per_gas = base_fee;
        assert_rejected("base fee", &payload, "base fee per gas exceeds 64 bits");
    }
}

/// The engine rejects attributes with a non-zero root, and no L2 block commits to one.
#[test]
fn driver_payload_leaves_out_the_envelope_beacon_root() {
    let mut envelope =
        sample_execution_payload_with_transactions(valid_payload().transactions.clone());
    envelope.parent_beacon_block_root = None;
    let expected = driver_payload_from_envelope(&envelope).unwrap();

    envelope.parent_beacon_block_root = Some(B256::repeat_byte(0x07));
    assert_eq!(driver_payload_from_envelope(&envelope).unwrap(), expected);
}

#[test]
fn validate_payload_rejects_malformed_extra_data() {
    let mut payload = valid_payload();
    for (case, extra_data, expected) in [
        ("6 bytes", &[0, 0, 0, 0, 0, 1][..], "invalid Shasta extra data length"),
        ("8 bytes", &[0, 0, 0, 0, 0, 0, 0, 1][..], "invalid Shasta extra data length"),
        ("percentage 101", &[101, 0, 0, 0, 0, 0, 1][..], "base fee sharing percentage"),
        ("empty", &[][..], "invalid Shasta extra data length"),
    ] {
        payload.extra_data = Bytes::copy_from_slice(extra_data);
        assert_rejected(case, &payload, expected);
    }
}

#[test]
fn validate_payload_rejects_malformed_transactions_lists() {
    let oversized = Bytes::from(vec![0u8; MAX_COMPRESSED_TX_LIST_BYTES + 1]);
    let oversized_decompressed = compress(&vec![0u8; 8 * 1024 * 1024 + 1]);
    let mut payload = valid_payload();
    for (case, transactions, expected) in [
        ("no list", vec![], "only one transaction list is allowed"),
        ("two lists", vec![compress(b"a"), compress(b"b")], "only one transaction list is allowed"),
        ("compressed size", vec![oversized], "compressed txlist exceeds max size"),
        ("raw size", vec![oversized_decompressed], "decompressed txlist exceeds max size"),
        ("not zlib", vec![Bytes::from_static(b"not-zlib-data")], "zlib decode failed"),
        ("not RLP", vec![compress(b"not-rlp")], "rlp decode failed"),
        (
            "no transactions",
            vec![encode_compressed_tx_list(vec![])],
            "empty transactions list, missing anchor transaction",
        ),
    ] {
        payload.transactions = transactions;
        assert_rejected(case, &payload, expected);
    }
}

#[test]
fn validate_payload_rejects_malformed_anchor_transactions() {
    let anchor = sample_anchor_address();
    let other_signer =
        NON_GOLDEN_SIGNER_PRIVATE_KEY.parse::<PrivateKeySigner>().expect("non-golden signer key");
    let other_signature =
        |hash| other_signer.sign_hash_sync(&hash).expect("sign anchor transaction");
    let mut payload = valid_payload();
    for (case, transactions, expected) in [
        (
            "wrong recipient",
            anchor_tx_list(
                Address::from([0x99u8; 20]),
                *ANCHOR_V4_SELECTOR,
                golden_touch_signature,
            ),
            "invalid anchor transaction recipient",
        ),
        (
            "wrong sender",
            anchor_tx_list(anchor, *ANCHOR_V4_SELECTOR, other_signature),
            "invalid anchor transaction sender",
        ),
        (
            "wrong method",
            anchor_tx_list(anchor, [1, 2, 3, 4], golden_touch_signature),
            "invalid anchor transaction method",
        ),
    ] {
        payload.transactions = vec![transactions];
        assert_rejected(case, &payload, expected);
    }
}

#[test]
fn normalizes_unsafe_payload_envelope_adds_missing_signature() {
    let wire_signature = [0xabu8; 65];
    let mut envelope = sample_execution_payload_with_transactions(vec![compress(b"valid")]);
    envelope.signature = None;
    let normalized = normalize_unsafe_payload_envelope(envelope, wire_signature);

    assert_eq!(normalized.signature, Some(wire_signature));
}

#[test]
fn normalizes_unsafe_payload_envelope_keeps_existing_signature() {
    let embedded = [0x11u8; 65];
    let wire_signature = [0xabu8; 65];
    let mut envelope = sample_execution_payload_with_transactions(vec![compress(b"valid")]);
    envelope.signature = Some(embedded);
    let normalized = normalize_unsafe_payload_envelope(envelope, wire_signature);

    assert_eq!(normalized.signature, Some(embedded));
}

#[test]
fn preconf_imports_need_a_written_origin_or_no_proposal() {
    assert!(should_enable_preconf_imports(true, None));
    // Genesis, before the first proposal.
    assert!(should_enable_preconf_imports(false, Some(1)));
    // Proposals exist without an origin.
    assert!(!should_enable_preconf_imports(false, Some(2)));
    assert!(!should_enable_preconf_imports(false, None));
}
