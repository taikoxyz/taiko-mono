mod common;

use std::time::Instant;

use alloy::{
    consensus::{TxEip1559, TxEip4844, TxEnvelope, TxLegacy, TypedTransaction},
    eips::{
        eip2718::Encodable2718,
        eip2930::{AccessList, AccessListItem},
    },
    network::{Ethereum, EthereumWallet, NetworkWallet},
    primitives::{Address, B256, Bytes, TxKind, U256},
};
use clap::Parser;
use common::{Behavior, FakeSigner, TEST_KEY, TestCa, TlsDir, key};
use ejector::{
    config::Config,
    remote_signer::{REMOTE_SIGNER_TIMEOUT, TlsFiles},
};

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
