//! Kept in its own test binary because it sets `GCE_METADATA_HOST` for the whole process.

mod common;

use std::{
    net::TcpListener,
    time::{SystemTime, UNIX_EPOCH},
};

use alloy::{
    consensus::TxEip1559,
    network::{Ethereum, EthereumWallet, NetworkWallet},
    primitives::{Address, TxKind},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use common::{FakeSigner, TEST_KEY, key};
use ejector::remote_signer::RemoteSigner;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const AUDIENCE: &str = "https://signer.example/";

fn id_token(expires_in_secs: u64) -> String {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).expect("clock after 1970").as_secs();
    let claims = serde_json::json!({ "aud": AUDIENCE, "exp": now + expires_in_secs });
    format!(
        "{}.{}.signature",
        URL_SAFE_NO_PAD.encode(r#"{"alg":"RS256","typ":"JWT"}"#),
        URL_SAFE_NO_PAD.encode(claims.to_string())
    )
}

async fn expect_token_fetches(metadata: &MockServer, token: &str, fetches: u64) {
    metadata.reset().await;
    Mock::given(method("GET"))
        .and(path("/computeMetadata/v1/instance/service-accounts/default/identity"))
        .and(query_param("audience", AUDIENCE))
        .and(query_param("format", "full"))
        .and(header("Metadata-Flavor", "Google"))
        .respond_with(ResponseTemplate::new(200).set_body_string(token))
        .expect(fetches)
        .mount(metadata)
        .await;
}

async fn expect_signed_with_token(signer: &MockServer, token: &str, requests: u64) {
    signer.reset().await;
    Mock::given(method("POST"))
        .and(header("authorization", format!("Bearer {token}")))
        .respond_with(FakeSigner::honest(key(TEST_KEY)))
        .expect(requests)
        .mount(signer)
        .await;
}

async fn sign_twice(signer: &MockServer) {
    let address = key(TEST_KEY).address();
    let remote = RemoteSigner::new(signer.uri().parse().expect("URI"), address, Some(AUDIENCE))
        .expect("remote signer should build");
    let wallet = EthereumWallet::from(remote);
    let tx = TxEip1559 {
        chain_id: 1,
        gas_limit: 21_000,
        max_fee_per_gas: 30_000_000_000,
        to: TxKind::Call(Address::with_last_byte(0xaa)),
        ..Default::default()
    };
    for _ in 0..2 {
        NetworkWallet::<Ethereum>::sign_transaction_from(&wallet, address, tx.clone().into())
            .await
            .expect("remote signing with an ID token");
    }
}

#[tokio::test]
async fn sends_google_id_token_from_metadata_server_when_audience_is_set() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake metadata server");
    let metadata_host = listener.local_addr().expect("local addr").to_string();
    // SAFETY: this binary has one test, and it sets the variable before starting any server.
    unsafe { std::env::set_var("GCE_METADATA_HOST", metadata_host) };
    let metadata = MockServer::builder().listener(listener).start().await;
    let signer = MockServer::start().await;

    let long_lived = id_token(3600);
    expect_token_fetches(&metadata, &long_lived, 1).await;
    expect_signed_with_token(&signer, &long_lived, 2).await;
    sign_twice(&signer).await;
    metadata.verify().await;
    signer.verify().await;

    let expiring = id_token(60);
    expect_token_fetches(&metadata, &expiring, 2).await;
    expect_signed_with_token(&signer, &expiring, 2).await;
    sign_twice(&signer).await;
    metadata.verify().await;
    signer.verify().await;
}
