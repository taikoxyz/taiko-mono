//! An in-process fake of op-signer: an HTTPS server that requires a client certificate and
//! answers `health_status` and `eth_signTransaction` with a known key.

use std::{
    convert::Infallible,
    fs,
    path::PathBuf,
    sync::{Arc, Mutex},
};

use alloy::{
    consensus::TypedTransaction, eips::Encodable2718, network::TxSignerSync,
    rpc::types::TransactionRequest, signers::local::PrivateKeySigner,
};
use alloy_primitives::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::{Request, Response, body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use rcgen::{BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, KeyPair};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::{
    net::TcpListener,
    task::{JoinHandle, JoinSet},
};
use tokio_rustls::{
    TlsAcceptor,
    rustls::{
        RootCertStore, ServerConfig,
        crypto::ring,
        pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer},
        server::WebPkiClientVerifier,
    },
};
use url::Url;

/// A throwaway CA whose keys and certificates exist only for one test.
pub struct TestCa {
    cert: rcgen::Certificate,
    key: KeyPair,
}

impl TestCa {
    pub fn generate() -> Self {
        let key = KeyPair::generate().expect("CA key");
        let mut params = CertificateParams::new(Vec::new()).expect("CA parameters");
        params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let cert = params.self_signed(&key).expect("CA certificate");
        Self { cert, key }
    }

    /// A server with a DNS or IP SAN that requires a client certificate signed by this CA.
    pub fn acceptor(&self, name: &str) -> TlsAcceptor {
        TlsAcceptor::from(Arc::new(server_config(self, name)))
    }

    /// Issues a certificate whose DNS or IP SAN is `name`.
    fn issue(&self, name: &str, usage: ExtendedKeyUsagePurpose) -> (rcgen::Certificate, KeyPair) {
        let key = KeyPair::generate().expect("leaf key");
        let mut params = CertificateParams::new(vec![name.to_owned()]).expect("leaf parameters");
        params.extended_key_usages = vec![usage];
        let cert = params.signed_by(&key, &self.cert, &self.key).expect("leaf certificate");
        (cert, key)
    }
}

/// The PEM files a signer client reads, in a temporary directory.
#[derive(Debug)]
pub struct SignerTlsFiles {
    /// The CA certificate that signs the signer's server certificate.
    pub ca: PathBuf,
    /// The client certificate.
    pub cert: PathBuf,
    /// The client certificate's key.
    pub key: PathBuf,
    /// Removes the files on drop.
    _dir: TempDir,
}

impl SignerTlsFiles {
    /// Trusts `server_ca` and holds a client certificate issued by `client_ca`.
    pub fn new(server_ca: &TestCa, client_ca: &TestCa) -> Self {
        let dir = tempfile::tempdir().expect("TLS directory");
        let files = Self {
            ca: dir.path().join("ca.crt"),
            cert: dir.path().join("tls.crt"),
            key: dir.path().join("tls.key"),
            _dir: dir,
        };
        fs::write(&files.ca, server_ca.cert.pem()).expect("write ca.crt");
        files.replace_client_cert(client_ca);
        files
    }

    /// Overwrites the client certificate and key in place; returns the new certificate.
    pub fn replace_client_cert(&self, ca: &TestCa) -> CertificateDer<'static> {
        let (cert, key) = ca.issue("lander", ExtendedKeyUsagePurpose::ClientAuth);
        fs::write(&self.cert, cert.pem()).expect("write tls.crt");
        fs::write(&self.key, key.serialize_pem()).expect("write tls.key");
        cert.der().clone()
    }
}

/// How the fake answers `eth_signTransaction`; it always answers `health_status`.
#[derive(Clone, Debug)]
pub enum SignerBehavior {
    /// Signs the requested transaction with this key.
    Sign(PrivateKeySigner),
    /// Signs the requested transaction with its nonce changed.
    SignOtherNonce(PrivateKeySigner),
    /// Refuses with this JSON-RPC error code and message.
    Refuse(i32, &'static str),
    /// Never answers.
    Hang,
}

/// The running fake; dropping it closes the port and every connection.
#[derive(Debug)]
pub struct FakeSigner {
    /// `https://localhost:<port>/`.
    pub url: Url,
    client_certs: Arc<Mutex<Vec<CertificateDer<'static>>>>,
    /// The accept loop, which owns the connections.
    task: JoinHandle<()>,
}

impl FakeSigner {
    /// Listens on a free port with a server certificate from `ca`, which must also have issued
    /// the client certificates.
    pub async fn start(ca: &TestCa, behavior: SignerBehavior) -> Self {
        Self::start_on(0, ca, behavior).await
    }

    /// [`Self::start`] on a given port, so that a stopped signer can come back.
    pub async fn start_on(port: u16, ca: &TestCa, behavior: SignerBehavior) -> Self {
        let listener = TcpListener::bind(("127.0.0.1", port)).await.expect("bind the fake signer");
        let port = listener.local_addr().expect("fake signer address").port();
        let acceptor = ca.acceptor("localhost");
        let client_certs = Arc::new(Mutex::new(Vec::new()));
        let task = tokio::spawn(serve(listener, acceptor, behavior, client_certs.clone()));
        let url = format!("https://localhost:{port}").parse().expect("fake signer URL");
        Self { url, client_certs, task }
    }

    /// Closes the port and every connection; returns once they are closed.
    pub async fn stop(&mut self) {
        self.task.abort();
        let _ = (&mut self.task).await;
    }

    /// The client certificate of every completed handshake, oldest first.
    pub fn client_certs(&self) -> Vec<CertificateDer<'static>> {
        self.client_certs.lock().expect("client certificates").clone()
    }
}

impl Drop for FakeSigner {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// A server for `name` that refuses clients without a certificate from `ca`.
fn server_config(ca: &TestCa, name: &str) -> ServerConfig {
    let provider = Arc::new(ring::default_provider());
    let mut roots = RootCertStore::empty();
    roots.add(ca.cert.der().clone()).expect("trust the test CA");
    let verifier = WebPkiClientVerifier::builder_with_provider(roots.into(), provider.clone())
        .build()
        .expect("client verifier");
    let (cert, key) = ca.issue(name, ExtendedKeyUsagePurpose::ServerAuth);
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der()));
    ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_client_cert_verifier(verifier)
        .with_single_cert(vec![cert.der().clone()], key)
        .expect("server certificate")
}

/// Serves each connection in its own task until the loop is aborted.
async fn serve(
    listener: TcpListener,
    acceptor: TlsAcceptor,
    behavior: SignerBehavior,
    client_certs: Arc<Mutex<Vec<CertificateDer<'static>>>>,
) {
    let mut connections = JoinSet::new();
    while let Ok((tcp, _)) = listener.accept().await {
        let (acceptor, behavior, client_certs) =
            (acceptor.clone(), behavior.clone(), client_certs.clone());
        connections.spawn(async move {
            let Ok(tls) = acceptor.accept(tcp).await else { return };
            let presented = tls.get_ref().1.peer_certificates().expect("a client certificate");
            client_certs.lock().expect("client certificates").push(presented[0].clone());
            let service = service_fn(move |request| respond(behavior.clone(), request));
            let _ = http1::Builder::new().serve_connection(TokioIo::new(tls), service).await;
        });
    }
}

/// Answers one JSON-RPC request.
async fn respond(
    behavior: SignerBehavior,
    request: Request<Incoming>,
) -> Result<Response<Full<hyper::body::Bytes>>, Infallible> {
    let body = request.into_body().collect().await.expect("request body").to_bytes();
    let call: Value = serde_json::from_slice(&body).expect("JSON-RPC request");
    let mut reply = json!({ "jsonrpc": "2.0", "id": call["id"] });
    match (call["method"].as_str(), behavior) {
        (Some("health_status"), _) => reply["result"] = json!(""),
        (Some("eth_signTransaction"), SignerBehavior::Sign(key)) => {
            reply["result"] = sign(&key, &call["params"][0], 0);
        }
        (Some("eth_signTransaction"), SignerBehavior::SignOtherNonce(key)) => {
            reply["result"] = sign(&key, &call["params"][0], 1);
        }
        (Some("eth_signTransaction"), SignerBehavior::Refuse(code, message)) => {
            reply["error"] = json!({ "code": code, "message": message });
        }
        (Some("eth_signTransaction"), SignerBehavior::Hang) => std::future::pending().await,
        (method, _) => panic!("unexpected method {method:?}"),
    }
    Ok(Response::new(Full::from(reply.to_string())))
}

/// Signs a blob transaction whose nonce is `nonce_offset` above the requested one. Panics when
/// the request carries the blobs, which must stay with the client.
fn sign(key: &PrivateKeySigner, args: &Value, nonce_offset: u64) -> Value {
    let mut args: TransactionRequest =
        serde_json::from_value(args.clone()).expect("params[0] should be TransactionArgs");
    assert!(args.sidecar.is_none(), "the request must not carry blobs");
    args.nonce = args.nonce.map(|nonce| nonce + nonce_offset);
    let tx = args.build_4844_without_sidecar().expect("blob TransactionArgs should be complete");
    let mut tx = TypedTransaction::from(tx);
    let signature = key.sign_transaction_sync(&mut tx).expect("the fake should sign");
    json!(Bytes::from(tx.into_envelope(signature).encoded_2718()))
}
