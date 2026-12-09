//! A transaction signer that signs through a remote JSON-RPC signer with `eth_signTransaction`,
//! so the signing key can live in a KMS-backed signing service.

use std::time::{SystemTime, UNIX_EPOCH};

use alloy::{
    consensus::{SignableTransaction, TxEnvelope, transaction::SignerRecoverable},
    eips::{eip2718::Decodable2718, eip2930::AccessList},
    network::TxSigner,
    primitives::{Address, B256, Bytes, Signature, U64, U128, U256},
};
use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use eyre::{WrapErr, bail, eyre};
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;
use url::Url;

const DEFAULT_METADATA_HOST: &str = "metadata.google.internal";
const ID_TOKEN_REFRESH_MARGIN_SECS: u64 = 5 * 60;

pub struct RemoteSigner {
    client: reqwest::Client,
    endpoint: Url,
    address: Address,
    id_token: Option<IdTokenSource>,
}

impl RemoteSigner {
    /// With `id_token_audience` set, every request carries a Google ID token for that audience
    /// from the metadata server at `GCE_METADATA_HOST` (default `metadata.google.internal`).
    pub fn new(
        endpoint: Url,
        address: Address,
        id_token_audience: Option<&str>,
    ) -> eyre::Result<Self> {
        Ok(Self {
            client: reqwest::Client::new(),
            endpoint,
            address,
            id_token: id_token_audience.map(IdTokenSource::new).transpose()?,
        })
    }

    async fn sign(&self, tx: &dyn SignableTransaction<Signature>) -> eyre::Result<Signature> {
        let raw = self.sign_remotely(&TransactionArgs::new(self.address, tx)).await?;
        let signed = TxEnvelope::decode_2718_exact(&raw)
            .wrap_err("remote signer returned an undecodable transaction")?;
        if signed.signature_hash() != tx.signature_hash() {
            bail!("remote signer signed a different transaction than requested");
        }
        let sender =
            signed.recover_signer().wrap_err("cannot recover sender of remotely signed tx")?;
        if sender != self.address {
            bail!("remote signer signed as {sender}, expected {}", self.address);
        }
        Ok(*signed.signature())
    }

    async fn sign_remotely(&self, args: &TransactionArgs<'_>) -> eyre::Result<Bytes> {
        let mut request = self.client.post(self.endpoint.clone()).json(&serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "eth_signTransaction",
            "params": [args],
        }));
        if let Some(id_token) = &self.id_token {
            request = request.bearer_auth(id_token.get(&self.client).await?);
        }
        let response = request.send().await?;
        let status = response.status();
        let body: JsonRpcResponse = serde_json::from_slice(&response.bytes().await?)
            .wrap_err_with(|| format!("remote signer returned HTTP {status}"))?;
        body.result.ok_or_else(|| {
            eyre!("remote signer returned an error: {}", body.error.unwrap_or_default())
        })
    }
}

#[async_trait]
impl TxSigner<Signature> for RemoteSigner {
    fn address(&self) -> Address {
        self.address
    }

    async fn sign_transaction(
        &self,
        tx: &mut dyn SignableTransaction<Signature>,
    ) -> alloy::signers::Result<Signature> {
        self.sign(tx).await.map_err(alloy::signers::Error::other)
    }
}

/// `eth_signTransaction` parameters with geth / op-signer field names. Blob sidecars are never
/// sent.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TransactionArgs<'a> {
    from: Address,
    #[serde(skip_serializing_if = "Option::is_none")]
    to: Option<Address>,
    gas: U64,
    #[serde(skip_serializing_if = "Option::is_none")]
    gas_price: Option<U128>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_fee_per_gas: Option<U128>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_priority_fee_per_gas: Option<U128>,
    value: U256,
    nonce: U64,
    data: &'a Bytes,
    #[serde(skip_serializing_if = "Option::is_none")]
    chain_id: Option<U64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    access_list: Option<&'a AccessList>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_fee_per_blob_gas: Option<U128>,
    #[serde(skip_serializing_if = "Option::is_none")]
    blob_versioned_hashes: Option<&'a [B256]>,
}

impl<'a> TransactionArgs<'a> {
    fn new(from: Address, tx: &'a dyn SignableTransaction<Signature>) -> Self {
        Self {
            from,
            to: tx.to(),
            gas: U64::from(tx.gas_limit()),
            gas_price: tx.gas_price().map(U128::from),
            max_fee_per_gas: tx.is_dynamic_fee().then(|| U128::from(tx.max_fee_per_gas())),
            max_priority_fee_per_gas: tx.max_priority_fee_per_gas().map(U128::from),
            value: tx.value(),
            nonce: U64::from(tx.nonce()),
            data: tx.input(),
            chain_id: tx.chain_id().map(U64::from),
            access_list: tx.access_list(),
            max_fee_per_blob_gas: tx.max_fee_per_blob_gas().map(U128::from),
            blob_versioned_hashes: tx.blob_versioned_hashes(),
        }
    }
}

#[derive(Deserialize)]
struct JsonRpcResponse {
    result: Option<Bytes>,
    error: Option<serde_json::Value>,
}

struct IdTokenSource {
    url: Url,
    cached: Mutex<Option<IdToken>>,
}

struct IdToken {
    value: String,
    expires_at: u64,
}

impl IdTokenSource {
    fn new(audience: &str) -> eyre::Result<Self> {
        let host =
            std::env::var("GCE_METADATA_HOST").unwrap_or_else(|_| DEFAULT_METADATA_HOST.to_owned());
        let mut url = Url::parse(&format!(
            "http://{host}/computeMetadata/v1/instance/service-accounts/default/identity"
        ))
        .wrap_err("invalid GCE_METADATA_HOST")?;
        url.query_pairs_mut().append_pair("audience", audience).append_pair("format", "full");
        Ok(Self { url, cached: Mutex::new(None) })
    }

    async fn get(&self, client: &reqwest::Client) -> eyre::Result<String> {
        let mut cached = self.cached.lock().await;
        let refresh_after = unix_now() + ID_TOKEN_REFRESH_MARGIN_SECS;
        if let Some(token) = cached.as_ref().filter(|token| token.expires_at > refresh_after) {
            return Ok(token.value.clone());
        }
        let value = client
            .get(self.url.clone())
            .header("Metadata-Flavor", "Google")
            .send()
            .await?
            .error_for_status()?
            .text()
            .await?;
        let expires_at = jwt_expiry(&value)?;
        Ok(cached.insert(IdToken { value, expires_at }).value.clone())
    }
}

/// Reads the `exp` claim without verifying the signature; the remote signer verifies it.
fn jwt_expiry(token: &str) -> eyre::Result<u64> {
    #[derive(Deserialize)]
    struct Claims {
        exp: u64,
    }
    let payload = token.split('.').nth(1).ok_or_else(|| eyre!("ID token is not a JWT"))?;
    let claims: Claims = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload)?)
        .wrap_err("ID token has no exp claim")?;
    Ok(claims.exp)
}

fn unix_now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
}
