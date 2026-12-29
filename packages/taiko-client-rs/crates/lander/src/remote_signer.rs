//! A transaction signer that calls op-signer's `eth_signTransaction` over mutual TLS, so the
//! landing key can live in a KMS.

use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use alloy::{consensus::SignableTransaction, network::TxSigner, signers};
use alloy_primitives::{Address, Signature};
use async_trait::async_trait;
use base_common_signer::RemoteSignerError;
use jsonrpsee::{
    core::{ClientError, client::ClientT},
    http_client::HttpClient,
    rpc_params,
};
use rustls::{
    ClientConfig, RootCertStore,
    crypto::ring,
    pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject},
};
use url::Url;

use crate::error::{LanderError, Result};

/// Deadline of one signer call: TLS handshake, request and response together.
const CALL_TIMEOUT: Duration = Duration::from_secs(10);

/// The PEM files for one service. Each connection target has its own identity and trust roots.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TlsFiles {
    /// The only CA certificates trusted for this server's certificate.
    pub ca: PathBuf,
    /// The client certificate chain that identifies the lander.
    pub cert: PathBuf,
    /// The client certificate's private key.
    pub key: PathBuf,
}

/// Signs through op-signer. Every call opens a new connection with the TLS files then on disk,
/// so a replaced certificate needs no restart.
pub struct RemoteSigner {
    /// The signer's HTTPS endpoint.
    endpoint: Url,
    /// The account whose signatures are accepted.
    address: Address,
    /// The TLS files, read for every call.
    tls: TlsFiles,
}

impl RemoteSigner {
    /// Checks the TLS files and that the signer answers `health_status`. An unusable file is
    /// [`LanderError::Configuration`], a failed call [`LanderError::Temporary`].
    pub async fn connect(endpoint: Url, address: Address, tls: TlsFiles) -> Result<Self> {
        let signer = Self { endpoint, address, tls };
        signer
            .client()?
            .request::<serde_json::Value, _>("health_status", rpc_params![])
            .await
            .map_err(|error| {
                LanderError::Temporary(format!("remote signer health check: {}", reason(&error)))
            })?;
        Ok(signer)
    }

    /// A client for one call.
    fn client(&self) -> Result<HttpClient> {
        HttpClient::builder()
            .with_custom_cert_store(self.tls.client_config()?)
            .request_timeout(CALL_TIMEOUT)
            .build(&self.endpoint)
            .map_err(|_| LanderError::Configuration("invalid remote signer URL".into()))
    }
}

#[async_trait]
impl TxSigner<Signature> for RemoteSigner {
    /// The configured account.
    fn address(&self) -> Address {
        self.address
    }

    /// Has op-signer sign `tx` and checks that the answer is `tx`, signed by the account.
    async fn sign_transaction(
        &self,
        tx: &mut dyn SignableTransaction<Signature>,
    ) -> signers::Result<Signature> {
        let client = self.client().map_err(signers::Error::other)?;
        base_common_signer::RemoteSigner::with_client(client, self.address)
            .sign_transaction(tx)
            .await
            .map_err(|error| {
                if let signers::Error::Other(source) = &error &&
                    let Some(RemoteSignerError::Rpc(rpc)) = source.downcast_ref()
                {
                    return signers::Error::message(format!("remote signer: {}", reason(rpc)));
                }
                error
            })
    }
}

impl TlsFiles {
    /// Reads the files into a client configuration that trusts only `ca`.
    pub(crate) fn client_config(&self) -> Result<ClientConfig> {
        let mut roots = RootCertStore::empty();
        for ca in certificates(&self.ca)? {
            roots.add(ca).map_err(|error| unusable(&self.ca, error))?;
        }
        let key = PrivateKeyDer::from_pem_slice(&read(&self.key)?)
            .map_err(|_| unusable(&self.key, "no PEM private key"))?;
        ClientConfig::builder_with_provider(Arc::new(ring::default_provider()))
            .with_safe_default_protocol_versions()
            .map_err(|error| LanderError::Configuration(format!("TLS versions: {error}")))?
            .with_root_certificates(roots)
            .with_client_auth_cert(certificates(&self.cert)?, key)
            .map_err(|error| LanderError::Configuration(format!("TLS client certificate: {error}")))
    }
}

/// The certificates of a PEM file, at least one.
fn certificates(path: &Path) -> Result<Vec<CertificateDer<'static>>> {
    CertificateDer::pem_slice_iter(&read(path)?)
        .collect::<std::result::Result<Vec<_>, _>>()
        .ok()
        .filter(|certificates| !certificates.is_empty())
        .ok_or_else(|| unusable(path, "no PEM certificate"))
}

/// Reads a TLS file.
fn read(path: &Path) -> Result<Vec<u8>> {
    std::fs::read(path).map_err(|error| unusable(path, error))
}

/// A TLS file that cannot be used; `reason` must not quote its content.
fn unusable(path: &Path, reason: impl std::fmt::Display) -> LanderError {
    LanderError::Configuration(format!("TLS file {}: {reason}", path.display()))
}

/// Why a call failed: every cause of a transport failure, but only the code of an RPC error and
/// nothing of a malformed response, whose errors quote it.
fn reason(error: &ClientError) -> String {
    match error {
        ClientError::Call(error) => format!("RPC error code {}", error.code()),
        ClientError::RequestTimeout => format!("no answer within {CALL_TIMEOUT:?}"),
        ClientError::Transport(error) => {
            let mut text = error.to_string();
            let mut source = error.source();
            while let Some(cause) = source {
                text = format!("{text}: {cause}");
                source = cause.source();
            }
            text
        }
        _ => "malformed response".into(),
    }
}

#[cfg(test)]
mod tests;
