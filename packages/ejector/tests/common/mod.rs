//! An in-process fake of a remote signer: it answers `eth_signTransaction` by building the
//! transaction from the request params and signing it with a known key.

use alloy::{
    consensus::TypedTransaction, eips::eip2718::Encodable2718, network::TxSignerSync,
    primitives::Bytes, rpc::types::TransactionRequest, signers::local::PrivateKeySigner,
};
use wiremock::{Request, Respond, ResponseTemplate};

pub const TEST_KEY: &str = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";

pub fn key(hex: &str) -> PrivateKeySigner {
    hex.parse().expect("test key should parse")
}

pub struct FakeSigner {
    pub key: PrivateKeySigner,
    pub tamper: fn(&mut TransactionRequest),
}

impl FakeSigner {
    pub fn honest(key: PrivateKeySigner) -> Self {
        Self { key, tamper: |_| {} }
    }
}

impl Respond for FakeSigner {
    fn respond(&self, request: &Request) -> ResponseTemplate {
        let body: serde_json::Value = request.body_json().expect("request should be JSON");
        assert_eq!(body["method"], "eth_signTransaction");
        let mut args: TransactionRequest = serde_json::from_value(body["params"][0].clone())
            .expect("params[0] should be TransactionArgs");
        (self.tamper)(&mut args);
        let mut tx: TypedTransaction = if args.blob_versioned_hashes.is_some() {
            args.build_4844_without_sidecar()
                .expect("blob TransactionArgs should be complete")
                .into()
        } else {
            args.build_typed_tx().expect("TransactionArgs should be complete")
        };
        let signature = self.key.sign_transaction_sync(&mut tx).expect("fake should sign");
        let raw = Bytes::from(tx.into_envelope(signature).encoded_2718());
        ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "jsonrpc": "2.0",
            "id": body["id"],
            "result": raw,
        }))
    }
}
