//! An in-process fake of op-signer: an HTTPS server that requires a client certificate from its
//! test CA and answers `health_status` and `eth_signTransaction` with a known key.

use std::{
    convert::Infallible,
    fs,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};

use alloy::{
    consensus::TypedTransaction, eips::eip2718::Encodable2718, network::TxSignerSync,
    primitives::Bytes, rpc::types::TransactionRequest, signers::local::PrivateKeySigner,
};
use ejector::remote_signer::TlsFiles;
use http_body_util::{BodyExt, Full};
use hyper::{Request, Response, body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use rcgen::{BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, KeyPair};
use tempfile::TempDir;
use tokio::net::TcpListener;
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

pub const TEST_KEY: &str = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";

pub fn key(hex: &str) -> PrivateKeySigner {
    hex.parse().expect("test key should parse")
}

/// A throwaway CA. Keys and certificates are generated per test run, never committed.
pub struct TestCa {
    cert: rcgen::Certificate,
    key: KeyPair,
}

impl TestCa {
    pub fn new() -> Self {
        let key = KeyPair::generate().expect("CA key");
        let mut params = CertificateParams::new(Vec::new()).expect("CA params");
        params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let cert = params.self_signed(&key).expect("CA certificate");
        Self { cert, key }
    }

    fn issue(&self, name: &str, usage: ExtendedKeyUsagePurpose) -> (rcgen::Certificate, KeyPair) {
        let key = KeyPair::generate().expect("leaf key");
        let mut params = CertificateParams::new(vec![name.to_owned()]).expect("leaf params");
        params.extended_key_usages = vec![usage];
        let cert = params.signed_by(&key, &self.cert, &self.key).expect("leaf certificate");
        (cert, key)
    }
}

/// The ca, cert and key files the signer under test reads, in a temporary directory.
pub struct TlsDir {
    _dir: TempDir,
    pub files: TlsFiles,
}

impl TlsDir {
    /// Trusts `server_ca` and holds a client certificate issued by `client_ca`.
    pub fn new(server_ca: &TestCa, client_ca: &TestCa) -> (Self, CertificateDer<'static>) {
        let dir = tempfile::tempdir().expect("temp dir");
        let files = TlsFiles {
            ca: dir.path().join("ca.crt"),
            cert: dir.path().join("tls.crt"),
            key: dir.path().join("tls.key"),
        };
        fs::write(&files.ca, server_ca.cert.pem()).expect("write ca.crt");
        let tls = Self { _dir: dir, files };
        let cert = tls.replace_client_cert(client_ca);
        (tls, cert)
    }

    /// Overwrites the client certificate and key in place with a new one from `ca`.
    pub fn replace_client_cert(&self, ca: &TestCa) -> CertificateDer<'static> {
        let (cert, key) = ca.issue("ejector", ExtendedKeyUsagePurpose::ClientAuth);
        fs::write(&self.files.cert, cert.pem()).expect("write tls.crt");
        fs::write(&self.files.key, key.serialize_pem()).expect("write tls.key");
        cert.der().clone()
    }
}

#[derive(Clone)]
pub enum Behavior {
    /// Signs the requested transaction with this key.
    Sign(PrivateKeySigner),
    /// Signs the requested transaction with its nonce changed.
    SignOtherNonce(PrivateKeySigner),
    /// Answers `health_status` but never answers `eth_signTransaction`.
    NeverAnswerSign,
    /// Refuses the first request as op-signer does when its KMS fails, then signs with this key.
    FailFirstSign(PrivateKeySigner),
}

pub struct FakeSigner {
    pub url: Url,
    client_certs: Arc<Mutex<Vec<CertificateDer<'static>>>>,
    sign_calls: Arc<AtomicUsize>,
}

impl FakeSigner {
    pub async fn start(ca: &TestCa, behavior: Behavior) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind fake signer");
        let port = listener.local_addr().expect("local addr").port();
        let acceptor = TlsAcceptor::from(Arc::new(server_config(ca)));
        let client_certs = Arc::new(Mutex::new(Vec::new()));
        let sign_calls = Arc::new(AtomicUsize::new(0));
        tokio::spawn(serve(listener, acceptor, behavior, client_certs.clone(), sign_calls.clone()));
        let url = format!("https://localhost:{port}").parse().expect("fake signer URL");
        Self { url, client_certs, sign_calls }
    }

    /// The number of `eth_signTransaction` requests received.
    pub fn sign_calls(&self) -> usize {
        self.sign_calls.load(Ordering::SeqCst)
    }

    /// The client certificate of every completed handshake, oldest first.
    pub fn client_certs(&self) -> Vec<CertificateDer<'static>> {
        self.client_certs.lock().expect("lock").clone()
    }
}

fn server_config(ca: &TestCa) -> ServerConfig {
    let provider = Arc::new(ring::default_provider());
    let mut roots = RootCertStore::empty();
    roots.add(ca.cert.der().clone()).expect("trust test CA");
    let client_verifier =
        WebPkiClientVerifier::builder_with_provider(roots.into(), provider.clone())
            .build()
            .expect("client verifier");
    let (cert, key) = ca.issue("localhost", ExtendedKeyUsagePurpose::ServerAuth);
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der()));
    ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_client_cert_verifier(client_verifier)
        .with_single_cert(vec![cert.der().clone()], key)
        .expect("server certificate")
}

async fn serve(
    listener: TcpListener,
    acceptor: TlsAcceptor,
    behavior: Behavior,
    client_certs: Arc<Mutex<Vec<CertificateDer<'static>>>>,
    sign_calls: Arc<AtomicUsize>,
) {
    while let Ok((tcp, _)) = listener.accept().await {
        let (acceptor, behavior, client_certs, sign_calls) =
            (acceptor.clone(), behavior.clone(), client_certs.clone(), sign_calls.clone());
        tokio::spawn(async move {
            let Ok(tls) = acceptor.accept(tcp).await else { return };
            let presented = tls.get_ref().1.peer_certificates().expect("client cert is required");
            client_certs.lock().expect("lock").push(presented[0].clone());
            let service =
                service_fn(move |request| respond(behavior.clone(), sign_calls.clone(), request));
            let _ = http1::Builder::new().serve_connection(TokioIo::new(tls), service).await;
        });
    }
}

async fn respond(
    behavior: Behavior,
    sign_calls: Arc<AtomicUsize>,
    request: Request<Incoming>,
) -> Result<Response<Full<hyper::body::Bytes>>, Infallible> {
    let body = request.into_body().collect().await.expect("request body").to_bytes();
    let call: serde_json::Value = serde_json::from_slice(&body).expect("JSON-RPC request");
    let mut reply = serde_json::json!({ "jsonrpc": "2.0", "id": call["id"] });
    match call["method"].as_str() {
        Some("health_status") => reply["result"] = serde_json::json!(""),
        Some("eth_signTransaction") => {
            let earlier_calls = sign_calls.fetch_add(1, Ordering::SeqCst);
            if matches!(behavior, Behavior::FailFirstSign(_)) && earlier_calls == 0 {
                reply["error"] =
                    serde_json::json!({ "code": -32010, "message": "KMS unavailable" });
            } else {
                reply["result"] = sign(&behavior, &call["params"][0]).await;
            }
        }
        method => panic!("unexpected method {method:?}"),
    }
    Ok(Response::new(Full::from(reply.to_string())))
}

async fn sign(behavior: &Behavior, args: &serde_json::Value) -> serde_json::Value {
    let mut args: TransactionRequest =
        serde_json::from_value(args.clone()).expect("params[0] should be TransactionArgs");
    let key = match behavior {
        Behavior::Sign(key) | Behavior::FailFirstSign(key) => key,
        Behavior::SignOtherNonce(key) => {
            args.nonce = args.nonce.map(|nonce| nonce + 1);
            key
        }
        Behavior::NeverAnswerSign => std::future::pending().await,
    };
    let mut tx: TypedTransaction = if args.blob_versioned_hashes.is_some() {
        args.build_4844_without_sidecar().expect("blob TransactionArgs should be complete").into()
    } else {
        args.build_typed_tx().expect("TransactionArgs should be complete")
    };
    let signature = key.sign_transaction_sync(&mut tx).expect("fake should sign");
    serde_json::json!(Bytes::from(tx.into_envelope(signature).encoded_2718()))
}
