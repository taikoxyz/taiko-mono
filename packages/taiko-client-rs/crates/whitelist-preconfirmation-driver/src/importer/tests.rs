use std::time::Duration;

use alethia_reth_consensus::validation::ANCHOR_V4_SELECTOR;
use alloy_consensus::{
    EthereumTypedTransaction, TxEip1559, TxEnvelope, transaction::SignableTransaction,
};
use alloy_eips::{Encodable2718, eip2930::AccessList};
use alloy_primitives::{Address, B256, Bloom, Bytes, U256};
use alloy_rpc_types_engine::ExecutionPayloadV1;
use alloy_signer::SignerSync;
use alloy_signer_local::PrivateKeySigner;
use protocol::{FixedKSigner, codec::ZlibTxListCodec};

use crate::{
    codec::{MAX_COMPRESSED_TX_LIST_BYTES, WhitelistExecutionPayloadEnvelope},
    error::WhitelistPreconfirmationDriverError,
};

use super::{
    cache_import::{CachedImportDisposition, classify_cached_import_error},
    ingress::is_stale_at_confirmed_tip,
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
    WhitelistExecutionPayloadEnvelope {
        end_of_sequencing: None,
        is_forced_inclusion: None,
        parent_beacon_block_root: None,
        header_difficulty: Some(U256::from(1_000_000u64)),
        execution_payload: ExecutionPayloadV1 {
            parent_hash: B256::from([0x10u8; 32]),
            fee_recipient: Address::from([0x11u8; 20]),
            state_root: B256::from([0x12u8; 32]),
            receipts_root: B256::from([0x13u8; 32]),
            logs_bloom: Bloom::default(),
            prev_randao: B256::from([0x14u8; 32]),
            block_number: 42,
            gas_limit: 30_000_000,
            gas_used: 21_000,
            timestamp: 1_735_000_000,
            extra_data: Bytes::from_static(&[0, 0, 0, 0, 0, 0, 1]),
            base_fee_per_gas: U256::from(1_000_000_000u64),
            block_hash: B256::from([0x15u8; 32]),
            transactions,
        },
        signature: Some([0x22u8; 65]),
    }
}

fn sample_unsigned_execution_payload_with_transactions(
    transactions: Vec<Bytes>,
) -> WhitelistExecutionPayloadEnvelope {
    let mut envelope = sample_execution_payload_with_transactions(transactions);
    envelope.signature = None;
    envelope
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

fn signed_anchor_tx_bytes(
    signer: &FixedKSigner,
    chain_id: u64,
    anchor_address: Address,
    selector: [u8; 4],
) -> Vec<u8> {
    let tx = TxEip1559 {
        chain_id,
        nonce: 0,
        max_fee_per_gas: 1_000_000_000,
        max_priority_fee_per_gas: 0,
        gas_limit: 210_000,
        to: alloy_primitives::TxKind::Call(anchor_address),
        value: U256::ZERO,
        access_list: AccessList::default(),
        input: Bytes::from(selector.to_vec()),
    };

    let sighash = tx.signature_hash();
    let mut hash_bytes = [0u8; 32];
    hash_bytes.copy_from_slice(sighash.as_slice());
    let signature =
        signer.sign_with_predefined_k(&hash_bytes).expect("sign anchor transaction bytes");

    let envelope =
        TxEnvelope::new_unhashed(EthereumTypedTransaction::Eip1559(tx), signature.signature);
    envelope.encoded_2718().to_vec()
}

fn standard_signed_anchor_tx_bytes(
    signer: &PrivateKeySigner,
    chain_id: u64,
    anchor_address: Address,
    selector: [u8; 4],
) -> Vec<u8> {
    let tx = TxEip1559 {
        chain_id,
        nonce: 0,
        max_fee_per_gas: 1_000_000_000,
        max_priority_fee_per_gas: 0,
        gas_limit: 210_000,
        to: alloy_primitives::TxKind::Call(anchor_address),
        value: U256::ZERO,
        access_list: AccessList::default(),
        input: Bytes::from(selector.to_vec()),
    };

    let signature = signer.sign_hash_sync(&tx.signature_hash()).expect("sign anchor transaction");
    let envelope = TxEnvelope::new_unhashed(EthereumTypedTransaction::Eip1559(tx), signature);
    envelope.encoded_2718().to_vec()
}

fn valid_anchor_tx_list(anchor_address: Address) -> Bytes {
    let signer = FixedKSigner::golden_touch().expect("golden touch signer");
    let tx_bytes =
        signed_anchor_tx_bytes(&signer, TEST_CHAIN_ID, anchor_address, *ANCHOR_V4_SELECTOR);
    encode_compressed_tx_list(vec![tx_bytes])
}

#[test]
fn drops_cached_import_errors_for_invalid_payload() {
    let err = WhitelistPreconfirmationDriverError::InvalidPayload("bad payload".to_string());
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Drop);
}

#[test]
fn drops_cached_import_errors_for_invalid_signature() {
    let err = WhitelistPreconfirmationDriverError::InvalidSignature("bad signature".to_string());
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Drop);
}

#[test]
fn defers_cached_import_errors_for_engine_syncing_driver_error() {
    let err = WhitelistPreconfirmationDriverError::Driver(driver::DriverError::EngineSyncing(42));
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Defer);
}

#[test]
fn defers_cached_import_errors_for_parent_mismatch() {
    let err =
        WhitelistPreconfirmationDriverError::Driver(driver::DriverError::PreconfParentMismatch {
            block_number: 42,
            expected: B256::from([0x11; 32]),
            actual: B256::from([0x22; 32]),
        });
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Defer);
}

#[test]
fn drops_cached_import_errors_for_invalid_block_driver_error() {
    let err =
        WhitelistPreconfirmationDriverError::Driver(driver::DriverError::PreconfInjectionFailed {
            block_number: 42,
            source: driver::sync::error::EngineSubmissionError::InvalidBlock(
                42,
                "invalid payload".to_string(),
            ),
        });
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Drop);
}

#[test]
fn drops_cached_import_errors_for_block_hash_mismatch() {
    let err =
        WhitelistPreconfirmationDriverError::Driver(driver::DriverError::PreconfInjectionFailed {
            block_number: 42,
            source: driver::sync::error::EngineSubmissionError::PayloadBlockHashMismatch {
                block_number: 42,
                expected: B256::from([0x11; 32]),
                actual: B256::from([0x22; 32]),
            },
        });
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Drop);
}

#[test]
fn defers_cached_import_errors_for_missing_payload_id_driver_error() {
    let err =
        WhitelistPreconfirmationDriverError::Driver(driver::DriverError::PreconfInjectionFailed {
            block_number: 42,
            source: driver::sync::error::EngineSubmissionError::MissingPayloadId,
        });
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Defer);
}

#[test]
fn propagates_cached_import_errors_for_non_payload_failures() {
    let err = WhitelistPreconfirmationDriverError::MissingInsertedBlock(42);
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Propagate);
}

#[test]
fn defers_cached_import_errors_for_preconf_enqueue_timeout() {
    let err =
        WhitelistPreconfirmationDriverError::Driver(driver::DriverError::PreconfEnqueueTimeout {
            waited: Duration::from_secs(1),
        });
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Defer);
}

#[test]
fn defers_cached_import_errors_for_preconf_response_timeout() {
    let err =
        WhitelistPreconfirmationDriverError::Driver(driver::DriverError::PreconfResponseTimeout {
            waited: Duration::from_secs(12),
        });
    assert_eq!(classify_cached_import_error(&err), CachedImportDisposition::Defer);
}

#[test]
fn validate_payload_rejects_missing_transactions_list() {
    let envelope = sample_execution_payload_with_transactions(Vec::new());
    let anchor_address = sample_anchor_address();

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("payload without tx list must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("only one transaction list is allowed")
    ));
}

#[test]
fn validate_payload_rejects_multiple_transactions_lists() {
    let envelope = sample_execution_payload_with_transactions(vec![compress(b"a"), compress(b"b")]);
    let anchor_address = sample_anchor_address();

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("payload with more than one tx list must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("only one transaction list is allowed")
    ));
}

#[test]
fn validate_payload_rejects_oversized_compressed_transactions_list() {
    let oversized = Bytes::from(vec![0u8; MAX_COMPRESSED_TX_LIST_BYTES + 1]);
    let envelope = sample_execution_payload_with_transactions(vec![oversized]);
    let anchor_address = sample_anchor_address();

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("oversized compressed tx list must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("compressed txlist exceeds max size")
    ));
}

#[test]
fn validate_payload_accepts_single_transactions_list_within_size_limit() {
    let anchor_address = sample_anchor_address();
    let envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);

    validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect("single tx list in range should be accepted");
}

#[test]
fn validate_payload_rejects_zero_timestamp() {
    let anchor_address = sample_anchor_address();
    let mut envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);
    envelope.execution_payload.timestamp = 0;

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("zero timestamp payload must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("non-zero timestamp is required")
    ));
}

#[test]
fn validate_payload_rejects_zero_fee_recipient() {
    let anchor_address = sample_anchor_address();
    let mut envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);
    envelope.execution_payload.fee_recipient = Address::ZERO;

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("zero fee recipient payload must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("empty L2 fee recipient")
    ));
}

#[test]
fn validate_payload_rejects_zero_gas_limit() {
    let anchor_address = sample_anchor_address();
    let mut envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);
    envelope.execution_payload.gas_limit = 0;

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("zero gas limit payload must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("non-zero gas limit is required")
    ));
}

#[test]
fn validate_payload_rejects_zero_base_fee() {
    let anchor_address = sample_anchor_address();
    let mut envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);
    envelope.execution_payload.base_fee_per_gas = U256::ZERO;

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("zero base fee payload must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("non-zero base fee per gas is required")
    ));
}

#[test]
fn validate_payload_rejects_malformed_extra_data() {
    let anchor_address = sample_anchor_address();
    let mut envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);

    for (extra_data, expected_error) in [
        (&[0, 0, 0, 0, 0, 1][..], "invalid Shasta extra data length"),
        (&[0, 0, 0, 0, 0, 0, 0, 1][..], "invalid Shasta extra data length"),
        (&[101, 0, 0, 0, 0, 0, 1][..], "base fee sharing percentage"),
        (&[][..], "invalid Shasta extra data length"),
    ] {
        envelope.execution_payload.extra_data = Bytes::copy_from_slice(extra_data);
        let err = validate_execution_payload_for_preconf(
            &envelope.execution_payload,
            TEST_CHAIN_ID,
            anchor_address,
        )
        .expect_err("malformed extra data must be rejected");
        assert!(
            matches!(err, WhitelistPreconfirmationDriverError::InvalidPayload(msg)
                if msg.contains(expected_error)),
            "expected {expected_error} for {extra_data:?}",
        );
    }
}

#[test]
fn validate_payload_accepts_extra_data_percentage_boundaries() {
    let anchor_address = sample_anchor_address();
    let mut envelope =
        sample_execution_payload_with_transactions(vec![valid_anchor_tx_list(anchor_address)]);

    for percentage in [0, 100] {
        envelope.execution_payload.extra_data =
            Bytes::copy_from_slice(&[percentage, 0, 0, 0, 0, 0, 1]);
        validate_execution_payload_for_preconf(
            &envelope.execution_payload,
            TEST_CHAIN_ID,
            anchor_address,
        )
        .expect("valid base fee sharing percentage must be accepted");
    }
}

#[test]
fn validate_payload_rejects_invalid_zlib_transactions_bytes() {
    let anchor_address = sample_anchor_address();
    let envelope =
        sample_execution_payload_with_transactions(vec![Bytes::from_static(b"not-zlib-data")]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("invalid zlib bytes must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("zlib decode failed")
    ));
}

#[test]
fn validate_payload_rejects_invalid_rlp_transactions_bytes() {
    let anchor_address = sample_anchor_address();
    let envelope = sample_execution_payload_with_transactions(vec![compress(b"not-rlp")]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("invalid RLP bytes must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("rlp decode failed")
    ));
}

#[test]
fn validate_payload_rejects_oversized_decompressed_transactions_bytes() {
    let anchor_address = sample_anchor_address();
    let oversized_decompressed = vec![0u8; 8 * 1024 * 1024 + 1];
    let envelope =
        sample_execution_payload_with_transactions(vec![compress(&oversized_decompressed)]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("oversized decompressed tx list must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("decompressed txlist exceeds max size")
    ));
}

#[test]
fn validate_payload_rejects_empty_decoded_transactions_list() {
    let anchor_address = sample_anchor_address();
    let envelope =
        sample_execution_payload_with_transactions(vec![encode_compressed_tx_list(vec![])]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("empty decoded tx list must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("empty transactions list, missing anchor transaction")
    ));
}

#[test]
fn validate_payload_rejects_anchor_with_wrong_recipient() {
    let anchor_address = sample_anchor_address();
    let signer = FixedKSigner::golden_touch().expect("golden touch signer");
    let wrong_recipient = Address::from([0x99u8; 20]);
    let tx_bytes =
        signed_anchor_tx_bytes(&signer, TEST_CHAIN_ID, wrong_recipient, *ANCHOR_V4_SELECTOR);
    let envelope =
        sample_execution_payload_with_transactions(vec![encode_compressed_tx_list(vec![tx_bytes])]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("wrong anchor recipient must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("invalid anchor transaction recipient")
    ));
}

#[test]
fn validate_payload_rejects_anchor_with_wrong_sender() {
    let anchor_address = sample_anchor_address();
    let signer =
        NON_GOLDEN_SIGNER_PRIVATE_KEY.parse::<PrivateKeySigner>().expect("non-golden signer key");
    let tx_bytes = standard_signed_anchor_tx_bytes(
        &signer,
        TEST_CHAIN_ID,
        anchor_address,
        *ANCHOR_V4_SELECTOR,
    );
    let envelope =
        sample_execution_payload_with_transactions(vec![encode_compressed_tx_list(vec![tx_bytes])]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("wrong anchor sender must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("invalid anchor transaction sender")
    ));
}

#[test]
fn validate_payload_rejects_anchor_with_wrong_method() {
    let anchor_address = sample_anchor_address();
    let signer = FixedKSigner::golden_touch().expect("golden touch signer");
    let tx_bytes = signed_anchor_tx_bytes(&signer, TEST_CHAIN_ID, anchor_address, [1, 2, 3, 4]);
    let envelope =
        sample_execution_payload_with_transactions(vec![encode_compressed_tx_list(vec![tx_bytes])]);

    let err = validate_execution_payload_for_preconf(
        &envelope.execution_payload,
        TEST_CHAIN_ID,
        anchor_address,
    )
    .expect_err("wrong anchor method must be rejected");
    assert!(matches!(
        err,
        WhitelistPreconfirmationDriverError::InvalidPayload(msg)
            if msg.contains("invalid anchor transaction method")
    ));
}

#[test]
fn normalizes_unsafe_payload_envelope_adds_missing_signature() {
    let wire_signature = [0xabu8; 65];
    let envelope = sample_unsigned_execution_payload_with_transactions(vec![compress(b"valid")]);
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
fn should_enable_preconf_imports_when_head_origin_written() {
    assert!(should_enable_preconf_imports(true, None));
}

#[test]
fn should_enable_preconf_imports_at_genesis_before_first_proposal() {
    assert!(should_enable_preconf_imports(false, Some(1)));
}

#[test]
fn should_not_enable_preconf_imports_when_proposals_exist_without_origin() {
    assert!(!should_enable_preconf_imports(false, Some(2)));
}

#[test]
fn should_not_enable_preconf_imports_when_next_proposal_id_unknown() {
    assert!(!should_enable_preconf_imports(false, None));
}

#[tokio::test]
async fn status_reports_signed_payload_waiting_for_parent() {
    use crate::{
        api::{
            WhitelistApiServer, WhitelistApiServerConfig, WhitelistApiService,
            WhitelistApiServiceParams,
        },
        cache::SharedPreconfState,
        codec::{DecodedUnsafePayload, block_signing_hash, encode_envelope_ssz},
        importer::{WhitelistPreconfirmationImporter, WhitelistPreconfirmationImporterParams},
        network::{NetworkCommand, NetworkEvent, handler::GossipsubInboundState},
    };
    use alloy_provider::ProviderBuilder;
    use arc_swap::ArcSwap;
    use axum::{
        Json, Router,
        routing::{get, post},
    };
    use bindings::{anchor::Anchor::AnchorInstance, inbox::Inbox::InboxInstance};
    use driver::{DriverConfig, EventSyncer};
    use libp2p::{PeerId, gossipsub::MessageAcceptance};
    use rpc::{
        SubscriptionSource,
        beacon::BeaconClient,
        client::{Client, ClientConfig, ShastaProtocolInstance},
    };
    use serde_json::{Value, json};
    use std::{
        sync::{
            Arc,
            atomic::{AtomicU64, Ordering},
        },
        time::{SystemTime, UNIX_EPOCH},
    };
    use tokio::{net::TcpListener, sync::mpsc};

    let head = Arc::new(AtomicU64::new(100));
    let rpc_head = head.clone();
    let app = Router::new()
        .route("/eth/v1/beacon/genesis", get(|| async { Json(json!({"data":{"genesis_time":"0"}})) }))
        .route("/eth/v1/config/spec", get(|| async { Json(json!({"data":{"SECONDS_PER_SLOT":"12","SLOTS_PER_EPOCH":"32"}})) }))
        .route("/", post(move |Json(req):Json<Value>| async move {
            let result = match req["method"].as_str().unwrap() {
                "taiko_headL1Origin" => json!({"blockID":"0x64","l2BlockHash":B256::ZERO,"buildPayloadArgsID":(vec![0u8;8]),"isForcedInclusion":false,"signature":format!("0x{}", "00".repeat(65))}),
                "eth_getBlockByNumber" if req["params"][0] == "latest" => {
                    let mut block = alloy_rpc_types::Block::<TxEnvelope>::default();
                    block.header.number = rpc_head.load(Ordering::Relaxed);
                    json!(block)
                }
                "eth_getBlockByNumber" => Value::Null,
                method => panic!("unexpected RPC {method}"),
            };
            Json(json!({"id": req["id"], "jsonrpc":"2.0", "result": result}))
        }));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = reqwest::Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let chain_id = 167_013;
    let cfg = DriverConfig::new(
        ClientConfig {
            l1_provider_source: SubscriptionSource::Http(url.clone()),
            l2_provider_url: url.clone(),
            l2_auth_provider_url: url.clone(),
            jwt_secret: Default::default(),
            inbox_address: Address::ZERO,
        },
        Duration::from_secs(1),
        url.clone(),
        None,
        None,
        true,
    );
    let l1_provider = ProviderBuilder::new().connect_http(url.clone());
    let l2_provider = ProviderBuilder::default().connect_http(url.clone());
    let rpc = Client {
        chain_id,
        shasta: ShastaProtocolInstance {
            inbox: InboxInstance::new(Address::ZERO, l1_provider.clone()),
            anchor: AnchorInstance::new(sample_anchor_address(), l2_provider.clone()),
        },
        l1_provider,
        l2_auth_provider: l2_provider.clone(),
        l2_provider,
    };
    let beacon_client = Arc::new(BeaconClient::new(url).await.unwrap());
    let event_syncer = Arc::new(EventSyncer::new(&cfg, rpc.clone()).await.unwrap());
    let state = SharedPreconfState::new(95);
    let (network_command_tx, mut rx) = mpsc::channel(8);
    let signer = PrivateKeySigner::random();
    let operator_set = Arc::new(ArcSwap::from_pointee([signer.address()].into()));
    let mut inbound = GossipsubInboundState::new(chain_id, operator_set.clone());
    let api = WhitelistApiService::new(WhitelistApiServiceParams {
        rpc: rpc.clone(),
        event_syncer: event_syncer.clone(),
        chain_id,
        signer: signer.clone(),
        network_command_tx: network_command_tx.clone(),
        beacon_client: beacon_client.clone(),
        operator_set,
        state: state.clone(),
    });
    let mut importer =
        WhitelistPreconfirmationImporter::new(WhitelistPreconfirmationImporterParams {
            rpc,
            event_syncer,
            chain_id,
            network_command_tx,
            beacon_client,
            state,
        });
    let server = WhitelistApiServer::start(
        WhitelistApiServerConfig {
            listen_addr: "127.0.0.1:0".parse().unwrap(),
            ..Default::default()
        },
        Arc::new(api),
    )
    .await
    .unwrap();
    let status = || async {
        reqwest::get(format!("{}/status", server.http_url()))
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .json::<Value>()
            .await
            .unwrap()["highestUnsafeL2PayloadBlockID"]
            .as_u64()
            .unwrap()
    };
    assert_eq!(status().await, 100);

    let tx = signed_anchor_tx_bytes(
        &FixedKSigner::golden_touch().unwrap(),
        chain_id,
        sample_anchor_address(),
        *ANCHOR_V4_SELECTOR,
    );
    let mut envelope =
        sample_execution_payload_with_transactions(vec![encode_compressed_tx_list(vec![tx])]);
    envelope.execution_payload.timestamp =
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs();
    envelope.execution_payload.block_number = 460;
    let block_hash = envelope.execution_payload.block_hash;
    envelope.signature = Some(
        signer
            .sign_hash_sync(&block_signing_hash(chain_id, block_hash.as_slice()))
            .unwrap()
            .as_rsy(),
    );
    let payload_bytes = encode_envelope_ssz(&envelope);
    let wire_signature =
        signer.sign_hash_sync(&block_signing_hash(chain_id, &payload_bytes)).unwrap().as_rsy();
    let payload = DecodedUnsafePayload { envelope, wire_signature, payload_bytes };
    assert!(matches!(inbound.validate_preconf_blocks(&payload), MessageAcceptance::Accept));
    importer
        .handle_event(NetworkEvent::UnsafePayload { from: PeerId::random(), payload })
        .await
        .unwrap();
    assert!(matches!(rx.try_recv().unwrap(), NetworkCommand::PublishUnsafeRequest { .. }));
    assert_eq!(status().await, 460);

    head.store(450, Ordering::Relaxed);
    assert_eq!(status().await, 460);
    head.store(461, Ordering::Relaxed);
    assert_eq!(status().await, 461);
    head.store(300, Ordering::Relaxed);
    assert_eq!(status().await, 300);

    let tx = signed_anchor_tx_bytes(
        &FixedKSigner::golden_touch().unwrap(),
        chain_id,
        sample_anchor_address(),
        *ANCHOR_V4_SELECTOR,
    );
    let mut reply =
        sample_execution_payload_with_transactions(vec![encode_compressed_tx_list(vec![tx])]);
    reply.execution_payload.timestamp =
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs();
    reply.execution_payload.block_number = 660;
    reply.execution_payload.block_hash = B256::repeat_byte(9);
    reply.execution_payload.parent_hash = B256::repeat_byte(8);
    reply.signature = Some(
        signer
            .sign_hash_sync(&block_signing_hash(
                chain_id,
                reply.execution_payload.block_hash.as_slice(),
            ))
            .unwrap()
            .as_rsy(),
    );
    assert!(matches!(inbound.validate_response(&reply), MessageAcceptance::Accept));
    importer
        .handle_event(NetworkEvent::UnsafeResponse { from: PeerId::random(), envelope: reply })
        .await
        .unwrap();
    assert!(matches!(rx.try_recv().unwrap(), NetworkCommand::PublishUnsafeRequest { .. }));
    assert_eq!(status().await, 300);
    server.stop().await;
}
