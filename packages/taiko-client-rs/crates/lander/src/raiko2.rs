//! Raiko2 proofs: one compact range job per batch, proved with SGX and SP1 as separate tasks, or
//! with SGX only. Raiko2 fetches the witnesses itself, and L1 checks the proofs when it estimates
//! the landing's gas.

use std::time::Duration;

use alloy::sol_types::SolValue;
use alloy_eips::eip4844::Blob;
use alloy_primitives::{Address, B256, Bytes, U256};
use async_trait::async_trait;
use reqwest::{Method, StatusCode};
use serde::{Deserialize, Serialize};
use url::Url;

use crate::{
    error::transport_reason,
    proof::{ProofError, ProofProvider},
    remote_signer::TlsFiles,
    types::PreparedBatch,
};

/// The compact job schema of `POST /v4/proof/etna`.
const SCHEMA: &str = "raiko2-etna-host-request-v1";

/// `ComposeVerifier.VerifierType.SGX_RETH`.
const SGX_RETH: u8 = 4;

/// `ComposeVerifier.VerifierType.SP1_RETH`.
const SP1_RETH: u8 = 6;

alloy::sol! {
    /// `ComposeVerifier.SubProof`.
    struct SubProof {
        uint8 verifierId;
        bytes proof;
    }
}

/// Where and how to reach Raiko2.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Raiko2Config {
    /// Base URL of the main Raiko2 service.
    pub url: Url,
    /// `x-api-key` value, when the service has a submit ACL.
    pub api_key: Option<String>,
    /// Optional client identity and private trust anchors for the Raiko2 HTTPS endpoint.
    pub tls: Option<TlsFiles>,
    /// Delay between task polls.
    pub poll_interval: Duration,
    /// Deadline of one HTTP request.
    pub request_timeout: Duration,
    /// Prove with SGX only, not with SGX and SP1.
    pub sgx_only: bool,
}

/// Proofs from the main Raiko2 service.
#[derive(Debug)]
pub struct Raiko2ProofProvider {
    /// HTTP client with the per-request deadline.
    client: reqwest::Client,
    /// Endpoint, key and timing.
    config: Raiko2Config,
}

impl Raiko2ProofProvider {
    /// Build the HTTP client; routes resolve below the URL's path, trailing slash or not.
    pub fn new(mut config: Raiko2Config) -> crate::Result<Self> {
        if !config.url.path().ends_with('/') {
            let path = format!("{}/", config.url.path());
            config.url.set_path(&path);
        }
        // A redirect could carry `x-api-key` to another origin; the routes are fixed.
        let mut builder = reqwest::Client::builder()
            .timeout(config.request_timeout)
            .redirect(reqwest::redirect::Policy::none());
        if let Some(tls) = &config.tls {
            if config.url.scheme() != "https" {
                return Err(crate::LanderError::Configuration(
                    "Raiko2 mutual TLS requires an HTTPS URL".into(),
                ));
            }
            builder = builder.https_only(true).tls_backend_preconfigured(tls.client_config()?);
        }
        let client = builder
            .build()
            .map_err(|e| crate::LanderError::Configuration(format!("Raiko2 client: {e}")))?;
        Ok(Self { client, config })
    }

    /// Return the task in Raiko2's success envelope.
    async fn call(
        &self,
        proof_type: &str,
        method: Method,
        path: &str,
        body: Option<&serde_json::Value>,
    ) -> Result<Task, ProofError> {
        let url = self.config.url.join(path).map_err(|e| ProofError::Rejected(e.to_string()))?;
        let mut request = self.client.request(method.clone(), url);
        if let Some(key) = &self.config.api_key {
            request = request.header("x-api-key", key);
        }
        if let Some(body) = body {
            request = request.json(body);
        }
        let target = format!("Raiko2 {proof_type} {path}");
        // reqwest errors render the URL, which can carry credentials.
        let response = request.send().await.map_err(|e| {
            ProofError::Temporary(format!("{target}: {}", transport_reason(&e.without_url())))
        })?;
        let status = response.status();
        let body = response.bytes().await.map_err(|e| {
            ProofError::Temporary(format!(
                "{target}: HTTP {status}: {}",
                transport_reason(&e.without_url())
            ))
        })?;
        if status.is_success() {
            return match serde_json::from_slice::<Envelope<Task>>(&body) {
                Ok(Envelope { status: reply, data: Some(data), .. }) if reply == "ok" => Ok(data),
                _ => Err(ProofError::Temporary(format!("{target}: malformed reply"))),
            };
        }
        // The status classifies the failure, whatever the body: a proxy can answer with HTML.
        let detail = serde_json::from_slice::<Envelope<serde::de::IgnoredAny>>(&body)
            .map(|e| format!(": {} {}", e.error.unwrap_or_default(), e.message.unwrap_or_default()))
            .unwrap_or_default();
        let message = format!("{target}: HTTP {status}{detail}");
        // An admission refusal is final; a lost task or an overloaded service is not.
        let final_refusal = method == Method::POST &&
            status.is_client_error() &&
            status != StatusCode::REQUEST_TIMEOUT &&
            status != StatusCode::TOO_MANY_REQUESTS;
        Err(if final_refusal {
            ProofError::Rejected(message)
        } else {
            ProofError::Temporary(message)
        })
    }

    /// Submit the batch for one proof type (a repost reattaches to the same task) and poll until
    /// the task ends. A failed task is retried unless its error code says that the range is too
    /// large.
    async fn sub_proof(
        &self,
        batch: &PreparedBatch,
        proof_type: &str,
        verifier_id: u8,
    ) -> Result<SubProof, ProofError> {
        let job = serde_json::json!({ "proof_type": proof_type, "job": host_request(batch) });
        let mut task = self.call(proof_type, Method::POST, "v4/proof/etna", Some(&job)).await?;
        let path = format!("v4/tasks/{}", task.task_id);
        loop {
            let reason = || {
                format!(
                    "Raiko2 {proof_type} task {} {}: {}",
                    task.task_id,
                    task.status,
                    task.error.as_deref().unwrap_or_default()
                )
            };
            match task.status.as_str() {
                "completed" => {
                    let proof = task.proof.ok_or_else(|| {
                        ProofError::Temporary(format!("Raiko2 {proof_type} {path} has no proof"))
                    })?;
                    return Ok(SubProof { verifierId: verifier_id, proof });
                }
                "cancelled" => return Err(ProofError::Cancelled(reason())),
                "failed"
                    if task.etna.as_ref().and_then(|etna| etna.error_code.as_deref()) ==
                        Some("resource_limit") =>
                {
                    return Err(ProofError::ResourceLimit(reason()))
                }
                "failed" => return Err(ProofError::Temporary(reason())),
                _ => tokio::time::sleep(self.config.poll_interval).await,
            }
            task = self.call(proof_type, Method::GET, &path, None).await?;
        }
    }
}

#[async_trait]
impl ProofProvider for Raiko2ProofProvider {
    /// Return every required proof, or the first failure. The other task then keeps running in
    /// Raiko2.
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        let sgx = self.sub_proof(batch, "sgx", SGX_RETH);
        let proofs = if self.config.sgx_only {
            vec![sgx.await?]
        } else {
            let (sgx, sp1) = tokio::try_join!(sgx, self.sub_proof(batch, "sp1", SP1_RETH))?;
            // `ComposeVerifier` requires ascending verifier ids.
            vec![sgx, sp1]
        };
        Ok(proofs.abi_encode().into())
    }
}

/// The response envelope shared by Raiko2's v4 routes.
#[derive(Deserialize)]
struct Envelope<T> {
    /// `ok` or `error`.
    status: String,
    /// The route's payload on success.
    data: Option<T>,
    /// Error code on failure.
    error: Option<String>,
    /// Error detail on failure.
    message: Option<String>,
}

/// The fields of a v4 task this client reads.
#[derive(Deserialize)]
struct Task {
    /// Opaque root task id.
    task_id: String,
    /// Root status; `completed`, `failed` and `cancelled` are terminal.
    status: String,
    /// Raw proof hex, once completed.
    proof: Option<Bytes>,
    /// Terminal error detail.
    error: Option<String>,
    /// The Etna range the task proves.
    etna: Option<TaskEtna>,
}

/// The Etna fields of a task.
#[derive(Deserialize)]
struct TaskEtna {
    /// The backend failure code.
    error_code: Option<String>,
}

/// Raiko2's `EtnaHostRequest`.
#[derive(Serialize)]
struct HostRequest<'a> {
    /// Always [`SCHEMA`].
    schema: &'static str,
    /// The exact public landing statement.
    statement: Statement<'a>,
    /// The original blobs, in statement order.
    original_blobs: &'a [Blob],
    /// The bare landing digest.
    expected_statement_hash: B256,
}

/// Raiko2's `LandStatementInput`: the snapshot's parent p plus the batch's public inputs.
#[derive(Serialize)]
struct Statement<'a> {
    /// L1 chain id.
    l1_chain_id: U256,
    /// L2 chain id.
    l2_chain_id: U256,
    /// Inbox address.
    inbox: Address,
    /// Recovery generation.
    generation: U256,
    /// EL hash of the parent p.
    parent_hash: B256,
    /// Comet hash of the parent p.
    parent_comet_hash: B256,
    /// Deployment configuration hash.
    config_hash: B256,
    /// The six `LandInput` words.
    input: Input,
    /// Hash of the reference header Q.
    l1_reference_block_hash: B256,
    /// Ordered blob versioned hashes.
    blob_hashes: &'a [B256],
    /// Cut leaves of every height strictly inside the range.
    cut_leaves: &'a [B256],
}

/// `LandInput` in Raiko2's field names.
#[derive(Serialize)]
struct Input {
    /// Parent height p.
    parent_height: U256,
    /// Terminal height h.
    last_height: U256,
    /// Terminal EL hash.
    last_block_hash: B256,
    /// Terminal Comet hash.
    last_comet_hash: B256,
    /// Terminal state root.
    last_state_root: B256,
    /// Reference block number of Q.
    l1_reference_block_number: U256,
}

/// Project the batch onto Raiko2's compact job.
fn host_request(batch: &PreparedBatch) -> HostRequest<'_> {
    let snapshot = &batch.snapshot;
    let input = &batch.input;
    HostRequest {
        schema: SCHEMA,
        statement: Statement {
            l1_chain_id: snapshot.l1_chain_id,
            l2_chain_id: U256::from(snapshot.l2_chain_id),
            inbox: snapshot.inbox,
            generation: U256::from(snapshot.generation),
            parent_hash: snapshot.checkpoint_hash,
            parent_comet_hash: snapshot.checkpoint_comet_hash,
            config_hash: snapshot.config_hash,
            input: Input {
                parent_height: input.parentHeight,
                last_height: input.lastHeight,
                last_block_hash: input.lastBlockHash,
                last_comet_hash: input.lastCometHash,
                last_state_root: input.lastStateRoot,
                l1_reference_block_number: input.l1ReferenceBlockNumber,
            },
            l1_reference_block_hash: batch.reference_hash,
            blob_hashes: &batch.blobs.versioned_hashes,
            cut_leaves: &batch.leaves,
        },
        original_blobs: &batch.blobs.sidecar.blobs,
        expected_statement_hash: batch.statement_hash,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{
        chain::batch,
        http::{Request, serve, serve_with_tls},
    };
    use serde_json::json;
    use std::{collections::HashMap, sync::Mutex};
    use test_harness::{SignerTlsFiles, TestCa};

    #[tokio::test]
    async fn host_request_matches_the_raiko2_schema() {
        let batch = batch().await;
        let json = serde_json::to_value(host_request(&batch)).unwrap();
        assert_eq!(json["schema"], SCHEMA);
        assert_eq!(
            json["expected_statement_hash"],
            serde_json::to_value(batch.statement_hash).unwrap()
        );
        let statement = &json["statement"];
        assert_eq!(
            statement["parent_hash"],
            serde_json::to_value(batch.snapshot.checkpoint_hash).unwrap()
        );
        assert_eq!(statement["input"].as_object().unwrap().len(), 6);
        assert_eq!(statement["input"]["last_height"], "0xc");
        assert_eq!(
            statement["l1_reference_block_hash"],
            serde_json::to_value(batch.reference_hash).unwrap()
        );
        assert_eq!(statement["cut_leaves"].as_array().unwrap().len(), batch.leaves.len());
        let blobs = json["original_blobs"].as_array().unwrap();
        assert_eq!(blobs.len(), batch.blobs.versioned_hashes.len());
        assert_eq!(blobs[0].as_str().unwrap().len(), 2 + 2 * 131_072);
        let mut keys: Vec<_> = statement.as_object().unwrap().keys().cloned().collect();
        keys.sort();
        assert_eq!(
            keys,
            [
                "blob_hashes",
                "config_hash",
                "cut_leaves",
                "generation",
                "inbox",
                "input",
                "l1_chain_id",
                "l1_reference_block_hash",
                "l2_chain_id",
                "parent_comet_hash",
                "parent_hash",
            ]
        );
    }

    fn provider_config(url: Url) -> Raiko2Config {
        Raiko2Config {
            url,
            api_key: Some("key".into()),
            tls: None,
            poll_interval: Duration::from_millis(1),
            request_timeout: Duration::from_secs(5),
            sgx_only: false,
        }
    }

    fn provider(url: Url) -> Raiko2ProofProvider {
        Raiko2ProofProvider::new(provider_config(url)).unwrap()
    }

    fn with_tls(url: Url, files: &SignerTlsFiles) -> crate::Result<Raiko2ProofProvider> {
        let tls =
            TlsFiles { ca: files.ca.clone(), cert: files.cert.clone(), key: files.key.clone() };
        Raiko2ProofProvider::new(Raiko2Config {
            tls: Some(tls),
            sgx_only: true,
            ..provider_config(url)
        })
    }

    #[test]
    fn tls_requires_https_and_valid_files_before_any_network_call() {
        let ca = TestCa::generate();
        let files = SignerTlsFiles::new(&ca, &ca);
        let http = "http://127.0.0.1".parse().unwrap();
        assert!(matches!(with_tls(http, &files), Err(crate::LanderError::Configuration(_))));
        std::fs::write(&files.key, "invalid-test-material").unwrap();
        let https = "https://127.0.0.1".parse().unwrap();
        let err = with_tls(https, &files).unwrap_err();
        assert!(matches!(err, crate::LanderError::Configuration(_)));
        assert!(!err.to_string().contains("invalid-test-material"));
    }

    #[tokio::test]
    async fn raiko2_mtls_checks_ip_and_both_identities_for_submit_and_poll() {
        let ca = TestCa::generate();
        let other = TestCa::generate();
        let batch = batch().await;
        let (url, seen) = serve_with_tls(Some((&ca, "127.0.0.1")), |r| {
            match (r.method.as_str(), r.path.as_str()) {
                ("POST", "/v4/proof/etna") => accepted(r),
                ("GET", "/v4/tasks/sgx") => {
                    let task = json!({"task_id":"sgx","status":"completed","proof":"0x07"});
                    (200, json!({"status":"ok","data":task}))
                }
                other => panic!("unexpected request {other:?}"),
            }
        })
        .await;

        for files in [SignerTlsFiles::new(&other, &ca), SignerTlsFiles::new(&ca, &other)] {
            let client = with_tls(url.clone(), &files).unwrap();
            assert!(client.prove(&batch).await.is_err());
        }
        assert!(seen.lock().unwrap().is_empty());
        let files = SignerTlsFiles::new(&ca, &ca);
        let (wrong_ip, rejected) = serve_with_tls(Some((&ca, "192.0.2.2")), accepted).await;
        let mut client = with_tls(wrong_ip.join("private-base/").unwrap(), &files).unwrap();
        client.config.api_key = Some("private-api-key".into());
        let Err(ProofError::Temporary(reason)) = client.prove(&batch).await else {
            panic!("a server IP mismatch should be retryable")
        };
        assert!(reason.contains("certificate not valid for name"), "{reason}");
        for secret in ["https://", "private-base", "private-api-key"] {
            assert!(!reason.contains(secret), "{reason}");
        }
        assert!(rejected.lock().unwrap().is_empty());

        let client = with_tls(url, &files).unwrap();
        client.prove(&batch).await.unwrap();
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 2);
        assert!(seen.iter().all(|r| r.key.as_deref() == Some("key")));
    }

    #[tokio::test]
    async fn truncated_response_reports_the_cause_without_the_url_key_or_body() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            net::TcpListener,
        };

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/private-base/", listener.local_addr().unwrap());
        tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(socket);
            let mut line = String::new();
            while stream.read_line(&mut line).await.unwrap() > 0 && line != "\r\n" {
                line.clear();
            }
            let reply = b"HTTP/1.1 503 Unavailable\r\nContent-Length: 42\r\n\r\nprivate-body";
            stream.write_all(reply).await.unwrap();
        });
        let mut client = provider(url.parse().unwrap());
        client.config.api_key = Some("private-api-key".into());
        let Err(ProofError::Temporary(reason)) =
            client.call("sgx", Method::GET, "v4/tasks/sgx", None).await
        else {
            panic!("a truncated response should be retryable")
        };
        assert!(reason.contains("Raiko2 sgx v4/tasks/sgx: HTTP 503"), "{reason}");
        assert!(reason.contains("end of file before message length reached"), "{reason}");
        for secret in ["http://", "private-base", "private-api-key", "private-body"] {
            assert!(!reason.contains(secret), "{reason}");
        }
    }

    /// Accept a submission as a task named after its proof type.
    fn accepted(request: &Request) -> (u16, serde_json::Value) {
        let id = &request.json()["proof_type"];
        (200, json!({"status":"ok","data":{"task_id":id,"status":"registered"}}))
    }

    #[tokio::test]
    async fn proves_one_job_with_sgx_and_sp1_whichever_finishes_first() {
        let batch = batch().await;
        for (sgx_polls, sp1_polls) in [(3, 9), (9, 3)] {
            let polls = Mutex::new(HashMap::new());
            let (url, seen) = serve(move |r| {
                let (id, needed, raw) = match (r.method.as_str(), r.path.as_str()) {
                    ("POST", "/api/v4/proof/etna") => return accepted(r),
                    ("GET", "/api/v4/tasks/sgx") => ("sgx", sgx_polls, vec![7; 89]),
                    ("GET", "/api/v4/tasks/sp1") => ("sp1", sp1_polls, vec![9; 420]),
                    other => panic!("unexpected request {other:?}"),
                };
                let mut polls = polls.lock().unwrap();
                let count = polls.entry(id).or_insert(0);
                *count += 1;
                let status = if *count < needed { "proving" } else { "completed" };
                (
                    200,
                    json!({"status":"ok","data":{
                        "task_id":id,"status":status,"proof":Bytes::from(raw),"error":null,
                        "etna":{"error_code":null},
                    }}),
                )
            })
            .await;
            let proof = provider(url.join("api").unwrap()).prove(&batch).await.unwrap();
            let decoded: Vec<_> = <Vec<SubProof>>::abi_decode(&proof)
                .unwrap()
                .into_iter()
                .map(|sub| (sub.verifierId, sub.proof.to_vec()))
                .collect();
            assert_eq!(decoded, [(4, vec![7; 89]), (6, vec![9; 420])]);
            // `abi.encode(subProofs)` starts with the array's offset.
            assert_eq!(U256::from_be_slice(&proof[..32]), U256::from(32));
            let seen = seen.lock().unwrap();
            assert!(seen.iter().all(|request| request.key.as_deref() == Some("key")));
            let (posts, gets): (Vec<_>, Vec<_>) = seen.iter().partition(|r| r.method == "POST");
            assert_eq!(gets.len(), sgx_polls + sp1_polls);
            let mut posts: Vec<_> = posts.into_iter().map(Request::json).collect();
            posts.sort_by_key(|body| body["proof_type"].to_string());
            let [sgx, sp1] = &posts[..] else { panic!("{} submissions", posts.len()) };
            assert_eq!((&sgx["proof_type"], &sp1["proof_type"]), (&json!("sgx"), &json!("sp1")));
            assert_eq!(sgx["job"]["schema"], SCHEMA);
            assert!(sgx["job"] == sp1["job"], "both provers get the same job");
        }
    }

    #[tokio::test]
    async fn only_sgx_only_mode_proves_with_a_raiko2_that_refuses_sp1() {
        let batch = batch().await;
        let (url, seen) = serve(|request| {
            assert_eq!(request.method, "POST");
            if request.json()["proof_type"] == "sgx" {
                let task = json!({"task_id":"sgx","status":"completed","proof":"0x07"});
                (200, json!({"status":"ok","data":task}))
            } else {
                (400, json!({"status":"error","error":"unsupported_proof_type"}))
            }
        })
        .await;
        let mut provider = provider(url);
        assert!(matches!(provider.prove(&batch).await, Err(ProofError::Rejected(_))));

        seen.lock().unwrap().clear();
        provider.config.sgx_only = true;
        let proof = provider.prove(&batch).await.unwrap();
        let decoded = <Vec<SubProof>>::abi_decode(&proof).unwrap();
        let [sgx] = &decoded[..] else { panic!("{} proofs", decoded.len()) };
        assert_eq!((sgx.verifierId, &sgx.proof[..]), (4, &[7][..]));
        assert_eq!(seen.lock().unwrap().len(), 1, "SP1 is never requested");
    }

    #[tokio::test]
    async fn a_repost_returns_finished_proofs_even_if_polls_are_refused() {
        let batch = batch().await;
        let (url, _) = serve(|request| match request.method.as_str() {
            "POST" => {
                let id = &request.json()["proof_type"];
                let proof = if id == "sgx" { "0x07" } else { "0x09" };
                (
                    200,
                    json!({"status":"ok","data":{"task_id":id,"status":"completed","proof":proof}}),
                )
            }
            _ => (429, json!({"status":"error","error":"rate_limited"})),
        })
        .await;
        let proof = provider(url).prove(&batch).await.unwrap();
        let decoded = <Vec<SubProof>>::abi_decode(&proof).unwrap();
        assert_eq!([&decoded[0].proof[..], &decoded[1].proof[..]], [[7], [9]]);
    }

    #[tokio::test]
    async fn either_failed_task_ends_the_proof_while_the_other_is_still_proving() {
        let batch = batch().await;
        for failing in ["sgx", "sp1"] {
            let reason = format!("Raiko2 {failing} task {failing} failed: RPC error");
            for (code, expected) in [
                (Some("resource_limit"), ProofError::ResourceLimit(reason.clone())),
                (Some("other"), ProofError::Temporary(reason.clone())),
                (None, ProofError::Temporary(reason)),
            ] {
                let (url, _) = serve(move |request| {
                    if request.method == "POST" {
                        return accepted(request);
                    }
                    let id = request.path.rsplit('/').next().unwrap();
                    let data = if id == failing {
                        json!({"task_id":id,"status":"failed","error":"RPC error",
                            "etna":{"error_code":code}})
                    } else {
                        json!({"task_id":id,"status":"proving"})
                    };
                    (200, json!({"status":"ok","data":data}))
                })
                .await;
                let proved =
                    tokio::time::timeout(Duration::from_secs(30), provider(url).prove(&batch))
                        .await
                        .expect("the other task must not hold back the failure");
                assert_eq!(proved, Err(expected));
            }
        }
    }

    #[tokio::test]
    async fn admission_refusals_are_final_and_task_failures_are_temporary() {
        let batch = batch().await;
        let refused = |status: u16| {
            move |request: &Request| {
                assert_eq!(request.method, "POST");
                (
                    status,
                    json!({"status":"error","error":"invalid_request","message":"range too large"}),
                )
            }
        };
        let (url, _) = serve(refused(400)).await;
        let error = provider(url).prove(&batch).await.unwrap_err();
        assert!(
            matches!(&error, ProofError::Rejected(m) if m.contains("range too large")),
            "{error}"
        );
        let (url, _) = serve(refused(503)).await;
        assert!(matches!(provider(url).prove(&batch).await, Err(ProofError::Temporary(_))));
        let (url, _) = serve(|request| match request.method.as_str() {
            "POST" if request.json()["proof_type"] == "sp1" => (
                400,
                json!({"status":"error","error":"unsupported_proof_type",
                    "message":"Etna supports only SGX"}),
            ),
            "POST" => accepted(request),
            _ => (200, json!({"status":"ok","data":{"task_id":"sgx","status":"proving"}})),
        })
        .await;
        let error = tokio::time::timeout(Duration::from_secs(30), provider(url).prove(&batch))
            .await
            .expect("the SGX task must not hold back the refusal")
            .unwrap_err();
        assert!(matches!(&error, ProofError::Rejected(m) if m.contains("sp1")), "{error}");
        // A proxy's non-JSON refusal is classified by its status.
        let (url, _) = serve(|_| (401, serde_json::Value::String("<html>".into()))).await;
        assert!(matches!(provider(url).prove(&batch).await, Err(ProofError::Rejected(_))));

        let task = |status: u16, body: serde_json::Value| {
            move |request: &Request| match request.method.as_str() {
                "POST" => {
                    (200, json!({"status":"ok","data":{"task_id":"task_1","status":"registered"}}))
                }
                _ => (status, body.clone()),
            }
        };
        let (url, _) = serve(task(404, json!({"status":"error","error":"task_not_found"}))).await;
        assert!(matches!(provider(url).prove(&batch).await, Err(ProofError::Temporary(_))));

        // A redirect is not followed, so the key never reaches another origin.
        let (url, seen) = serve(|_| (307, json!({"status":"error"}))).await;
        assert!(matches!(provider(url).prove(&batch).await, Err(ProofError::Temporary(_))));
        assert!(seen.lock().unwrap().len() <= 2, "at most one request per proof type");

        let (url, _) = serve(task(
            200,
            json!({"status":"ok","data":{"task_id":"task_1","status":"cancelled"}}),
        ))
        .await;
        assert!(matches!(provider(url).prove(&batch).await, Err(ProofError::Cancelled(_))));
    }
}
