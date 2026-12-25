use std::fs;

use alloy::{
    consensus::TxEnvelope,
    eips::Encodable2718,
    network::{EthereumWallet, NetworkTransactionBuilder},
    rpc::types::TransactionRequest,
    signers::local::PrivateKeySigner,
};
use alloy_primitives::Bytes;
use base_tx_manager::TxManagerError;
use test_harness::{FakeSigner, SignerBehavior, SignerTlsFiles, TestCa, dev_signer};
use tokio::time::Instant;

use super::*;
use crate::{
    test_utils::chain::batch,
    tx::{land_calldata, tx_error},
};

/// Signs a landing the way the transaction manager does.
async fn sign_landing(wallet: &EthereumWallet) -> Result<TxEnvelope> {
    let batch = batch().await;
    let mut request = TransactionRequest {
        max_fee_per_blob_gas: Some(3),
        sidecar: Some(batch.blobs.sidecar.clone().into()),
        ..Default::default()
    }
    .to(batch.snapshot.inbox)
    .input(Bytes::from(land_calldata(&batch, &Bytes::from_static(&[0]))).into())
    .nonce(7)
    .gas_limit(900_000)
    .max_fee_per_gas(30)
    .max_priority_fee_per_gas(2);
    request.chain_id = Some(1);
    request.populate_blob_hashes();
    NetworkTransactionBuilder::build(request, wallet)
        .await
        .map_err(|error| tx_error(TxManagerError::Sign(error.to_string())))
}

async fn connect(fake: &FakeSigner, files: &SignerTlsFiles) -> Result<EthereumWallet> {
    let tls = TlsFiles { ca: files.ca.clone(), cert: files.cert.clone(), key: files.key.clone() };
    RemoteSigner::connect(fake.url.clone(), dev_signer().address(), tls).await.map(Into::into)
}

/// A signer with this behavior and a wallet that passed its health check.
async fn connected(
    behavior: SignerBehavior,
) -> (TestCa, FakeSigner, SignerTlsFiles, EthereumWallet) {
    let ca = TestCa::generate();
    let files = SignerTlsFiles::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, behavior).await;
    let wallet = connect(&fake, &files).await.unwrap();
    (ca, fake, files, wallet)
}

fn assert_retryable_without_url(error: &LanderError, fake: &FakeSigner) {
    assert!(error.is_retryable(), "{error}");
    let port = fake.url.port().unwrap().to_string();
    assert!(!error.to_string().contains("localhost"), "{error}");
    assert!(!error.to_string().contains(&port), "{error}");
}

#[tokio::test]
async fn a_remotely_signed_landing_equals_the_locally_signed_one() {
    let (_ca, _fake, _files, remote) = connected(SignerBehavior::Sign(dev_signer())).await;
    let local = EthereumWallet::from(dev_signer());
    let expected = sign_landing(&local).await.unwrap().encoded_2718();
    assert!(sign_landing(&remote).await.unwrap().encoded_2718() == expected);
}

#[tokio::test]
async fn a_signature_by_another_key_or_over_other_fields_is_rejected() {
    for (behavior, reason) in [
        (SignerBehavior::Sign(PrivateKeySigner::random()), "signer mismatch"),
        (SignerBehavior::SignOtherNonce(dev_signer()), "content mismatch"),
    ] {
        let (_ca, _fake, _files, wallet) = connected(behavior).await;
        let error = sign_landing(&wallet).await.unwrap_err();
        assert!(error.to_string().contains(reason), "{error}");
    }
}

#[tokio::test]
async fn every_call_presents_the_client_certificate_then_on_disk() {
    let ca = TestCa::generate();
    let files = SignerTlsFiles::new(&ca, &ca);
    let fake = FakeSigner::start(&ca, SignerBehavior::Sign(dev_signer())).await;
    let first = files.replace_client_cert(&ca);
    let wallet = connect(&fake, &files).await.unwrap();
    let second = files.replace_client_cert(&ca);
    sign_landing(&wallet).await.unwrap();
    assert_eq!(fake.client_certs(), [first, second]);
}

#[tokio::test]
async fn a_failed_signature_is_retryable_and_names_its_cause() {
    let other = TestCa::generate();

    let refusal = SignerBehavior::Refuse(-32011, "to address not authorized");
    let (_ca, fake, _files, wallet) = connected(refusal).await;
    let error = sign_landing(&wallet).await.unwrap_err();
    assert_retryable_without_url(&error, &fake);
    assert!(error.to_string().ends_with("RPC error code -32011"), "{error}");

    let (_ca, fake, files, wallet) = connected(SignerBehavior::Sign(dev_signer())).await;
    files.replace_client_cert(&other);
    let error = sign_landing(&wallet).await.unwrap_err();
    assert_retryable_without_url(&error, &fake);
    assert!(error.to_string().contains("received fatal alert"), "{error}");

    fs::copy(SignerTlsFiles::new(&other, &other).ca, &files.ca).unwrap();
    let error = sign_landing(&wallet).await.unwrap_err();
    assert_retryable_without_url(&error, &fake);
    assert!(error.to_string().contains("invalid peer certificate"), "{error}");

    let (_ca, mut fake, _files, wallet) = connected(SignerBehavior::Sign(dev_signer())).await;
    fake.stop().await;
    let error = sign_landing(&wallet).await.unwrap_err();
    assert_retryable_without_url(&error, &fake);
    assert!(error.to_string().contains("Connection refused"), "{error}");
}

#[tokio::test]
async fn a_signer_that_never_answers_fails_the_call_at_the_deadline() {
    let (_ca, _fake, _files, wallet) = connected(SignerBehavior::Hang).await;
    tokio::time::pause();
    let started = Instant::now();
    let error = sign_landing(&wallet).await.unwrap_err();
    assert_eq!(started.elapsed().as_secs(), 10, "{error}");
    assert!(error.is_retryable(), "{error}");
}

#[tokio::test]
async fn an_unusable_tls_file_stops_the_start_and_a_failed_health_check_does_not() {
    let (ca, other) = (TestCa::generate(), TestCa::generate());
    let fake = FakeSigner::start(&ca, SignerBehavior::Sign(dev_signer())).await;

    let error = connect(&fake, &SignerTlsFiles::new(&ca, &other)).await.unwrap_err();
    assert_retryable_without_url(&error, &fake);

    let files = SignerTlsFiles::new(&ca, &ca);
    let secret = "private-key-material-must-never-appear";
    let other_key = fs::read_to_string(SignerTlsFiles::new(&ca, &ca).key).unwrap();
    for (path, content) in [
        (&files.ca, ""),
        (&files.cert, ""),
        (&files.key, secret),
        (&files.key, &format!("-----BEGIN {secret}\n")),
        (&files.key, &other_key),
    ] {
        let valid = fs::read(path).unwrap();
        fs::write(path, content).unwrap();
        let error = connect(&fake, &files).await.unwrap_err();
        assert!(matches!(error, LanderError::Configuration(_)), "{error}");
        assert!(!error.to_string().contains(secret), "{error}");
        fs::write(path, valid).unwrap();
    }
    fs::remove_file(&files.cert).unwrap();
    let error = connect(&fake, &files).await.unwrap_err();
    assert!(matches!(error, LanderError::Configuration(_)), "{error}");
}
