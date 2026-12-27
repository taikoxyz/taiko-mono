mod common;

use std::{
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use alloy::{
    consensus::{Transaction, TxEip1559, TxEip4844, TxEnvelope, TxLegacy, TypedTransaction},
    eips::{
        eip2718::{Decodable2718, Encodable2718},
        eip2930::{AccessList, AccessListItem},
    },
    network::{Ethereum, EthereumWallet, NetworkWallet},
    primitives::{Address, B256, Bytes, TxKind, U256},
    sol_types::{SolCall, SolValue},
};
use clap::Parser;
use common::{Behavior, FakeSigner, TEST_KEY, TestCa, TlsDir, key};
use ejector::{
    bindings::IPreconfWhitelist::{
        operatorCountCall, operatorMappingCall, operatorsCall, removeOperatorCall,
    },
    config::Config,
    remote_signer::{REMOTE_SIGNER_TIMEOUT, TlsFiles},
    utils::eject::eject_operator_by_address,
};
use serde_json::{Value, json};
use wiremock::{Mock, MockServer, Request, ResponseTemplate, matchers::method};

const OTHER_KEY: &str = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d";

fn unsigned_txs() -> [TypedTransaction; 3] {
    let to = Address::with_last_byte(0xaa);
    [
        TxEip1559 {
            chain_id: 1,
            nonce: 7,
            gas_limit: 120_000,
            max_fee_per_gas: 30_000_000_000,
            max_priority_fee_per_gas: 1_000_000_000,
            to: TxKind::Call(to),
            value: U256::ZERO,
            access_list: AccessList(vec![AccessListItem {
                address: to,
                storage_keys: vec![B256::with_last_byte(1)],
            }]),
            input: Bytes::from_static(&[0xde, 0xad, 0xbe, 0xef]),
        }
        .into(),
        TxLegacy {
            chain_id: Some(1),
            nonce: 8,
            gas_price: 20_000_000_000,
            gas_limit: 21_000,
            to: TxKind::Call(to),
            value: U256::from(1),
            input: Bytes::new(),
        }
        .into(),
        TxEip4844 {
            chain_id: 1,
            nonce: 9,
            gas_limit: 100_000,
            max_fee_per_gas: 30_000_000_000,
            max_priority_fee_per_gas: 1_000_000_000,
            to,
            value: U256::ZERO,
            access_list: AccessList::default(),
            blob_versioned_hashes: vec![B256::with_last_byte(1)],
            max_fee_per_blob_gas: 1_000_000,
            input: Bytes::new(),
        }
        .into(),
    ]
}

fn eip1559() -> TypedTransaction {
    let [eip1559, ..] = unsigned_txs();
    eip1559
}

async fn sign(
    wallet: &EthereumWallet,
    tx: TypedTransaction,
) -> Result<TxEnvelope, alloy::signers::Error> {
    let sender = NetworkWallet::<Ethereum>::default_signer_address(wallet);
    NetworkWallet::<Ethereum>::sign_transaction_from(wallet, sender, tx).await
}

/// Builds the wallet the way the ejector does at startup, from its config.
async fn remote_wallet(signer: &FakeSigner, tls: &TlsFiles) -> eyre::Result<EthereumWallet> {
    let address = key(TEST_KEY).address().to_string();
    let [ca, cert, tls_key] = [&tls.ca, &tls.cert, &tls.key].map(|path| path.display().to_string());
    Config::parse_from([
        "ejector",
        "--preconf-whitelist-address",
        "0x1123",
        "--remote-signer-url",
        signer.url.as_str(),
        "--remote-signer-address",
        &address,
        "--remote-signer-tls-ca",
        &ca,
        "--remote-signer-tls-cert",
        &cert,
        "--remote-signer-tls-key",
        &tls_key,
    ])
    .l1_signer()
    .await
}

async fn sign_eip1559_with(behavior: Behavior) -> Result<TxEnvelope, alloy::signers::Error> {
    let ca = TestCa::new();
    let (tls, _) = TlsDir::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, behavior).await;
    let wallet = remote_wallet(&fake, &tls.files).await.expect("remote signer should start");
    sign(&wallet, eip1559()).await
}

#[tokio::test]
async fn remote_signer_matches_local_key_byte_for_byte() {
    let ca = TestCa::new();
    let (tls, _) = TlsDir::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, Behavior::Sign(key(TEST_KEY))).await;
    let local = EthereumWallet::from(key(TEST_KEY));
    let remote = remote_wallet(&fake, &tls.files).await.expect("remote signer should start");

    assert_eq!(NetworkWallet::<Ethereum>::default_signer_address(&remote), key(TEST_KEY).address());
    for tx in unsigned_txs() {
        let local_raw = sign(&local, tx.clone()).await.expect("local signing").encoded_2718();
        let remote_raw = sign(&remote, tx.clone()).await.expect("remote signing").encoded_2718();
        assert_eq!(remote_raw, local_raw, "{tx:?}");
    }
}

#[tokio::test]
async fn rejects_transaction_signed_by_another_key() {
    let err = sign_eip1559_with(Behavior::Sign(key(OTHER_KEY)))
        .await
        .expect_err("another sender must be rejected");

    assert!(err.to_string().contains("remote signer signed as"), "{err}");
}

#[tokio::test]
async fn rejects_transaction_with_different_fields() {
    let err = sign_eip1559_with(Behavior::SignOtherNonce(key(TEST_KEY)))
        .await
        .expect_err("a different transaction must be rejected");

    assert!(err.to_string().contains("signed a different transaction"), "{err}");
}

#[tokio::test]
async fn fake_signer_refuses_a_client_without_certificate() {
    let ca = TestCa::new();
    let (tls, _) = TlsDir::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, Behavior::Sign(key(TEST_KEY))).await;
    let ca_pem = std::fs::read(&tls.files.ca).expect("read ca.crt");
    let client = reqwest::Client::builder()
        .use_rustls_tls()
        .add_root_certificate(reqwest::Certificate::from_pem(&ca_pem).expect("CA"))
        .build()
        .expect("client");

    let result = client
        .post(fake.url.clone())
        .body(r#"{"jsonrpc":"2.0","id":1,"method":"health_status","params":[]}"#)
        .send()
        .await;

    assert!(result.is_err(), "{result:?}");
}

#[tokio::test]
async fn startup_fails_with_a_client_certificate_from_another_ca() {
    let (ca, other) = (TestCa::new(), TestCa::new());
    let (tls, _) = TlsDir::new(&ca, &other);
    let fake = FakeSigner::start(&ca, Behavior::Sign(key(TEST_KEY))).await;

    let err = remote_wallet(&fake, &tls.files).await.expect_err("wrong client cert must fail");

    assert!(err.to_string().contains("health check failed"), "{err}");
    assert!(fake.client_certs().is_empty());
}

#[tokio::test]
async fn startup_fails_when_the_server_certificate_is_not_from_the_configured_ca() {
    let (ca, other) = (TestCa::new(), TestCa::new());
    let (tls, _) = TlsDir::new(&other, &ca);
    let fake = FakeSigner::start(&ca, Behavior::Sign(key(TEST_KEY))).await;

    let err = remote_wallet(&fake, &tls.files).await.expect_err("untrusted server must fail");

    assert!(err.to_string().contains("health check failed"), "{err}");
    assert!(fake.client_certs().is_empty());
}

#[tokio::test]
async fn next_handshake_presents_the_client_certificate_replaced_on_disk() {
    let ca = TestCa::new();
    let (tls, first) = TlsDir::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, Behavior::Sign(key(TEST_KEY))).await;
    let wallet = remote_wallet(&fake, &tls.files).await.expect("remote signer should start");
    sign(&wallet, eip1559()).await.expect("signing with the first certificate");

    let second = tls.replace_client_cert(&ca);
    sign(&wallet, eip1559()).await.expect("signing with the replaced certificate");

    let presented = fake.client_certs();
    assert_eq!(presented.first(), Some(&first));
    assert_eq!(presented.last(), Some(&second));
    assert_ne!(first, second);
}

#[tokio::test]
async fn signing_fails_within_the_deadline_when_the_signer_never_answers() {
    let ca = TestCa::new();
    let (tls, _) = TlsDir::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, Behavior::NeverAnswerSign).await;
    let wallet = remote_wallet(&fake, &tls.files).await.expect("health check should pass");

    let started = Instant::now();
    let result = tokio::time::timeout(REMOTE_SIGNER_TIMEOUT * 2, sign(&wallet, eip1559()))
        .await
        .expect("signing must fail before twice the deadline");
    let elapsed = started.elapsed();

    assert!(result.is_err(), "{result:?}");
    assert!(elapsed >= REMOTE_SIGNER_TIMEOUT, "failed after {elapsed:?}, before the deadline");
}

const WHITELIST: Address = Address::with_last_byte(0xff);
const CULPRIT: Address = Address::with_last_byte(1);
const SECOND: Address = Address::with_last_byte(2);
const THIRD: Address = Address::with_last_byte(3);

/// An L1 node with the operator whitelist. It mines every transaction at once.
struct FakeL1 {
    server: MockServer,
    /// The active operators, by whitelist index.
    operators: Arc<Mutex<Vec<Address>>>,
    sent: Arc<Mutex<Vec<TxEnvelope>>>,
}

impl FakeL1 {
    /// With `lose_sends`, the node takes a transaction but its answer does not arrive.
    async fn start(operators: &[Address], lose_sends: bool) -> Self {
        let server = MockServer::start().await;
        let operators = Arc::new(Mutex::new(operators.to_vec()));
        let sent = Arc::new(Mutex::new(Vec::new()));
        let state = (operators.clone(), sent.clone());
        Mock::given(method("POST"))
            .respond_with(move |request: &Request| {
                let call: Value = serde_json::from_slice(&request.body).expect("JSON-RPC request");
                if call["method"] == "eth_sendRawTransaction" {
                    let raw: Bytes = serde_json::from_value(call["params"][0].clone()).expect("tx");
                    let tx = TxEnvelope::decode_2718_exact(&raw).expect("signed transaction");
                    state.1.lock().expect("lock").push(tx);
                    if lose_sends {
                        return ResponseTemplate::new(502);
                    }
                }
                let result = answer(&call, &state.0.lock().expect("lock"));
                ResponseTemplate::new(200)
                    .set_body_json(json!({ "jsonrpc": "2.0", "id": call["id"], "result": result }))
            })
            .mount(&server)
            .await;
        Self { server, operators, sent }
    }

    async fn eject_culprit(&self, wallet: EthereumWallet, min_operators: u64) -> eyre::Result<()> {
        let url = self.server.uri().parse().expect("L1 URL");
        eject_operator_by_address(url, wallet, WHITELIST, CULPRIT, min_operators).await
    }

    /// The operator index of every `removeOperator` transaction sent.
    fn removed_indexes(&self) -> Vec<U256> {
        let sent = self.sent.lock().expect("lock");
        sent.iter()
            .map(|tx| {
                removeOperatorCall::abi_decode(tx.input()).expect("removeOperator")._operatorId
            })
            .collect()
    }
}

fn answer(call: &Value, operators: &[Address]) -> Value {
    match call["method"].as_str().expect("method") {
        "eth_chainId" => json!("0x1"),
        "eth_getTransactionCount" => json!("0x0"),
        "eth_estimateGas" => json!("0x186a0"),
        "eth_feeHistory" => json!({
            "oldestBlock": "0x1",
            "baseFeePerGas": ["0x1", "0x1"],
            "gasUsedRatio": [0.5],
            "reward": [["0x1"]],
        }),
        "eth_sendRawTransaction" => json!(B256::with_last_byte(1)),
        "eth_getTransactionReceipt" => json!({
            "transactionHash": call["params"][0],
            "transactionIndex": "0x0",
            "blockHash": B256::with_last_byte(2),
            "blockNumber": "0x1",
            "from": Address::ZERO,
            "to": WHITELIST,
            "cumulativeGasUsed": "0x1",
            "gasUsed": "0x1",
            "effectiveGasPrice": "0x1",
            "contractAddress": null,
            "logs": [],
            "logsBloom": format!("0x{}", "0".repeat(512)),
            "type": "0x2",
            "status": "0x1",
        }),
        "eth_call" => {
            let data = call["params"][0]["input"].clone();
            let data: Bytes = serde_json::from_value(data).expect("calldata");
            json!(Bytes::from(whitelist_call(&data, operators)))
        }
        method => panic!("unexpected method {method}"),
    }
}

fn whitelist_call(data: &[u8], operators: &[Address]) -> Vec<u8> {
    if let Ok(call) = operatorsCall::abi_decode(data) {
        let index = operators.iter().position(|operator| *operator == call.0);
        let active_since = U256::from(u8::from(index.is_some()));
        return (active_since, U256::ZERO, U256::from(index.unwrap_or_default()), call.0)
            .abi_encode();
    }
    if let Ok(call) = operatorMappingCall::abi_decode(data) {
        return operators[call.0.to::<usize>()].abi_encode();
    }
    operatorCountCall::abi_decode(data).expect("a whitelist call");
    U256::from(operators.len()).abi_encode()
}

/// Ejects the culprit while the first signature fails and the whitelist becomes `operators` before
/// the next attempt.
async fn eject_through_a_failed_signature(operators: &[Address], min_operators: u64) -> Vec<U256> {
    let ca = TestCa::new();
    let (tls, _) = TlsDir::new(&ca, &ca);
    let signer = FakeSigner::start(&ca, Behavior::FailFirstSign(key(TEST_KEY))).await;
    let wallet = remote_wallet(&signer, &tls.files).await.expect("remote signer should start");
    let l1 = FakeL1::start(&[SECOND, THIRD, CULPRIT], false).await;

    let change_whitelist = async {
        while signer.sign_calls() == 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        *l1.operators.lock().expect("lock") = operators.to_vec();
    };
    let (ejected, ()) = tokio::join!(l1.eject_culprit(wallet, min_operators), change_whitelist);
    ejected.expect("the ejection should get past one failed signature");
    l1.removed_indexes()
}

#[tokio::test]
async fn ejects_for_a_reorg_after_a_failed_signature() {
    // The culprit moved from index 2 to index 0 between the attempts.
    let removed = eject_through_a_failed_signature(&[CULPRIT, THIRD], 1).await;

    assert_eq!(removed, [U256::ZERO]);
}

#[tokio::test]
async fn keeps_min_operators_that_a_failed_signature_delayed() {
    let removed = eject_through_a_failed_signature(&[CULPRIT, THIRD], 2).await;

    assert!(removed.is_empty(), "{removed:?}");
}

/// Once the first removal is mined, its index names another operator.
#[tokio::test]
async fn never_sends_a_second_removal_when_the_first_may_be_on_its_way() {
    let l1 = FakeL1::start(&[SECOND, CULPRIT, THIRD], true).await;

    let ejected = l1.eject_culprit(EthereumWallet::from(key(TEST_KEY)), 1).await;

    assert!(ejected.is_err());
    assert_eq!(l1.removed_indexes(), [U256::from(1)]);
}
