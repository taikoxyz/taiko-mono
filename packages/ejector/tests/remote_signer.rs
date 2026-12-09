mod common;

use alloy::{
    consensus::{TxEip1559, TxEip4844, TxEnvelope, TxLegacy, TypedTransaction},
    eips::{
        eip2718::Encodable2718,
        eip2930::{AccessList, AccessListItem},
    },
    network::{Ethereum, EthereumWallet, NetworkWallet},
    primitives::{Address, B256, Bytes, TxKind, U256},
};
use common::{FakeSigner, TEST_KEY, key};
use ejector::remote_signer::RemoteSigner;
use wiremock::{Mock, MockServer, matchers::method};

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

async fn sign(
    wallet: &EthereumWallet,
    tx: TypedTransaction,
) -> Result<TxEnvelope, alloy::signers::Error> {
    let sender = NetworkWallet::<Ethereum>::default_signer_address(wallet);
    NetworkWallet::<Ethereum>::sign_transaction_from(wallet, sender, tx).await
}

fn remote_wallet(server: &MockServer) -> EthereumWallet {
    let endpoint = server.uri().parse().expect("mock server URI should parse");
    RemoteSigner::new(endpoint, key(TEST_KEY).address(), None)
        .expect("remote signer should build")
        .into()
}

#[tokio::test]
async fn remote_signer_matches_local_key_byte_for_byte() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(FakeSigner::honest(key(TEST_KEY)))
        .mount(&server)
        .await;
    let local = EthereumWallet::from(key(TEST_KEY));
    let remote = remote_wallet(&server);

    for tx in unsigned_txs() {
        let local_raw = sign(&local, tx.clone()).await.expect("local signing").encoded_2718();
        let remote_raw = sign(&remote, tx.clone()).await.expect("remote signing").encoded_2718();
        assert_eq!(remote_raw, local_raw, "{tx:?}");
    }

    let requests = server.received_requests().await.expect("request recording is on");
    assert_eq!(requests.len(), 3);
    assert!(requests.iter().all(|request| !request.headers.contains_key("authorization")));
    let body: serde_json::Value = requests[0].body_json().expect("request should be JSON");
    let mut fields: Vec<&str> = body["params"][0]
        .as_object()
        .expect("params[0] should be an object")
        .keys()
        .map(String::as_str)
        .collect();
    fields.sort_unstable();
    assert_eq!(
        fields,
        [
            "accessList",
            "chainId",
            "data",
            "from",
            "gas",
            "maxFeePerGas",
            "maxPriorityFeePerGas",
            "nonce",
            "to",
            "value"
        ]
    );
}

async fn sign_eip1559_with(fake: FakeSigner) -> Result<TxEnvelope, alloy::signers::Error> {
    let server = MockServer::start().await;
    Mock::given(method("POST")).respond_with(fake).expect(1).mount(&server).await;
    let [eip1559, ..] = unsigned_txs();
    sign(&remote_wallet(&server), eip1559).await
}

#[tokio::test]
async fn rejects_transaction_signed_by_another_key() {
    let err = sign_eip1559_with(FakeSigner::honest(key(OTHER_KEY)))
        .await
        .expect_err("another sender must be rejected");

    assert!(err.to_string().contains("remote signer signed as"), "{err}");
}

#[tokio::test]
async fn rejects_transaction_with_different_fields() {
    let fake =
        FakeSigner { key: key(TEST_KEY), tamper: |args| args.nonce = args.nonce.map(|n| n + 1) };

    let err = sign_eip1559_with(fake).await.expect_err("a different transaction must be rejected");

    assert!(err.to_string().contains("signed a different transaction"), "{err}");
}
