//! A transaction signer that signs through op-signer's `eth_signTransaction` over mTLS, so the
//! signing key can live in a KMS-backed signing service.

use std::{path::PathBuf, time::Duration};

use alloy::{
    consensus::{SignableTransaction, TxEnvelope, transaction::SignerRecoverable},
    eips::{eip2718::Decodable2718, eip2930::AccessList},
    network::TxSigner,
    primitives::{Address, B256, Bytes, Signature, U64, U128, U256},
};
use async_trait::async_trait;
use eyre::{WrapErr, bail, eyre};
use reqwest::{Certificate, Identity};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use url::Url;

/// Deadline for one signer call: TLS handshake, request and response together.
pub const REMOTE_SIGNER_TIMEOUT: Duration = Duration::from_secs(10);

/// PEM files for the mTLS connection. `ca` is the only trust root for the signer's server
/// certificate; `cert` and `key` are the client certificate the signer identifies us by.
#[derive(Debug, Clone)]
pub struct TlsFiles {
    pub ca: PathBuf,
    pub cert: PathBuf,
    pub key: PathBuf,
}

pub struct RemoteSigner {
    endpoint: Url,
    address: Address,
    tls: TlsFiles,
}

impl RemoteSigner {
    /// Fails unless the signer answers `health_status`, so a wrong endpoint, CA or client
    /// certificate is a startup error.
    pub async fn connect(endpoint: Url, address: Address, tls: TlsFiles) -> eyre::Result<Self> {
        if endpoint.scheme() != "https" {
            bail!("remote signer URL must be https, got {endpoint}");
        }
        let signer = Self { endpoint, address, tls };
        signer
            .call::<serde_json::Value>("health_status", serde_json::json!([]))
            .await
            .wrap_err("remote signer health check failed")?;
        Ok(signer)
    }

    async fn sign(&self, tx: &dyn SignableTransaction<Signature>) -> eyre::Result<Signature> {
        let args = TransactionArgs::new(self.address, tx);
        let raw: Bytes = self.call("eth_signTransaction", serde_json::json!([args])).await?;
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

    async fn call<T: DeserializeOwned>(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> eyre::Result<T> {
        let response = self
            .client()?
            .post(self.endpoint.clone())
            .json(&serde_json::json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": method,
                "params": params,
            }))
            .send()
            .await?;
        let status = response.status();
        let body: JsonRpcResponse<T> = serde_json::from_slice(&response.bytes().await?)
            .wrap_err_with(|| format!("remote signer returned HTTP {status}"))?;
        body.result.ok_or_else(|| {
            eyre!("remote signer returned an error: {}", body.error.unwrap_or_default())
        })
    }

    /// Builds a new client for every call, so each call's TLS handshake presents the
    /// certificate currently on disk.
    fn client(&self) -> eyre::Result<reqwest::Client> {
        let read = |path: &PathBuf| {
            std::fs::read(path).wrap_err_with(|| format!("cannot read {}", path.display()))
        };
        let mut identity = read(&self.tls.cert)?;
        identity.push(b'\n');
        identity.extend(read(&self.tls.key)?);
        let mut builder = reqwest::Client::builder()
            .use_rustls_tls()
            .tls_built_in_root_certs(false)
            .identity(Identity::from_pem(&identity)?)
            .timeout(REMOTE_SIGNER_TIMEOUT);
        for ca in Certificate::from_pem_bundle(&read(&self.tls.ca)?)? {
            builder = builder.add_root_certificate(ca);
        }
        Ok(builder.build()?)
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
struct JsonRpcResponse<T> {
    result: Option<T>,
    error: Option<serde_json::Value>,
}
