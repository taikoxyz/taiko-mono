//! Raiko2 SGX proofs: one compact range job per batch, submitted and polled to completion.
//! Raiko2 fetches the witnesses itself, and L1 checks the proof when it estimates the landing's
//! gas.

use std::time::Duration;

use alloy::sol_types::SolValue;
use alloy_eips::eip4844::Blob;
use alloy_primitives::{Address, B256, Bytes, U256};
use async_trait::async_trait;
use reqwest::{Method, StatusCode};
use serde::{Deserialize, Serialize};
use url::Url;

use crate::{
    proof::{ProofError, ProofProvider},
    types::PreparedBatch,
};

/// The compact job schema of `POST /v4/proof/etna`.
const SCHEMA: &str = "raiko2-etna-host-request-v1";

/// `ComposeVerifier.VerifierType.SGX_RETH`.
const SGX_RETH: u8 = 4;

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
    /// Delay between task polls.
    pub poll_interval: Duration,
    /// Deadline of one HTTP request.
    pub request_timeout: Duration,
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
        let client = reqwest::Client::builder()
            .timeout(config.request_timeout)
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|e| crate::LanderError::Configuration(format!("Raiko2 client: {e}")))?;
        Ok(Self { client, config })
    }

    /// Return the task in Raiko2's success envelope.
    async fn call(
        &self,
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
        // reqwest errors render the URL, which can carry credentials.
        let response = request
            .send()
            .await
            .map_err(|e| ProofError::Temporary(format!("Raiko2 {path}: {}", e.without_url())))?;
        let status = response.status();
        let body = response.bytes().await.map_err(|e| {
            ProofError::Temporary(format!("Raiko2 {path}: HTTP {status}: {}", e.without_url()))
        })?;
        if status.is_success() {
            return match serde_json::from_slice::<Envelope<Task>>(&body) {
                Ok(Envelope { status: reply, data: Some(data), .. }) if reply == "ok" => Ok(data),
                _ => Err(ProofError::Temporary(format!("Raiko2 {path}: malformed reply"))),
            };
        }
        // The status classifies the failure, whatever the body: a proxy can answer with HTML.
        let detail = serde_json::from_slice::<Envelope<serde::de::IgnoredAny>>(&body)
            .map(|e| format!(": {} {}", e.error.unwrap_or_default(), e.message.unwrap_or_default()))
            .unwrap_or_default();
        let message = format!("Raiko2 {path}: HTTP {status}{detail}");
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
}

#[async_trait]
impl ProofProvider for Raiko2ProofProvider {
    /// Submit (a repost reattaches to the same task) and poll until the task ends. A failed task
    /// is retried unless its error code says that the range is too large.
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        let job = serde_json::json!({ "proof_type": "sgx", "job": host_request(batch) });
        let submitted = self.call(Method::POST, "v4/proof/etna", Some(&job)).await?;
        let path = format!("v4/tasks/{}", submitted.task_id);
        loop {
            let task = self.call(Method::GET, &path, None).await?;
            let reason = || {
                format!(
                    "Raiko2 task {} {}: {}",
                    task.task_id,
                    task.status,
                    task.error.as_deref().unwrap_or_default()
                )
            };
            match task.status.as_str() {
                "completed" => {
                    let proof = task.proof.ok_or_else(|| {
                        ProofError::Temporary(format!("Raiko2 task {} has no proof", task.task_id))
                    })?;
                    return Ok(vec![SubProof { verifierId: SGX_RETH, proof }].abi_encode().into());
                }
                "cancelled" => return Err(ProofError::Cancelled(reason())),
                "failed"
                    if task.etna.as_ref().and_then(|etna| etna.error_code.as_deref()) ==
                        Some("resource_limit") =>
                {
                    return Err(ProofError::ResourceLimit)
                }
                "failed" => return Err(ProofError::Temporary(reason())),
                _ => tokio::time::sleep(self.config.poll_interval).await,
            }
        }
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
    /// Raw SGX proof hex, once completed.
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
        http::{Request, serve},
    };
    use serde_json::json;
    use std::sync::{Arc, Mutex};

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

    #[test]
    fn routes_resolve_below_a_path_prefix() {
        let mut config = provider(Url::parse("http://raiko2/api").unwrap()).config;
        assert_eq!(config.url.join("v4/proof/etna").unwrap().path(), "/api/v4/proof/etna");
        config = provider(Url::parse("http://raiko2").unwrap()).config;
        assert_eq!(config.url.join("v4/tasks/t").unwrap().path(), "/v4/tasks/t");
    }

    fn provider(url: Url) -> Raiko2ProofProvider {
        Raiko2ProofProvider::new(Raiko2Config {
            url,
            api_key: Some("key".into()),
            poll_interval: Duration::from_millis(1),
            request_timeout: Duration::from_secs(5),
        })
        .unwrap()
    }

    #[tokio::test]
    async fn submits_once_then_polls_the_task_until_it_completes() {
        let batch = batch().await;
        let raw = Bytes::from(vec![7; 89]);
        let polls = Arc::new(Mutex::new(0));
        let counter = polls.clone();
        let (url, seen) = serve(move |r| match (r.method.as_str(), r.path.as_str()) {
            ("POST", "/v4/proof/etna") => {
                (200, json!({"status":"ok","data":{"task_id":"task_1","status":"registered"}}))
            }
            ("GET", "/v4/tasks/task_1") => {
                let mut polls = counter.lock().unwrap();
                *polls += 1;
                let status = if *polls < 3 { "proving" } else { "completed" };
                (
                    200,
                    json!({"status":"ok","data":{
                        "task_id":"task_1","status":status,"proof":raw,"error":null,
                        "etna":{"error_code":null},
                    }}),
                )
            }
            other => panic!("unexpected request {other:?}"),
        })
        .await;
        let proof = provider(url).prove(&batch).await.unwrap();
        let decoded = <Vec<SubProof>>::abi_decode(&proof).unwrap();
        assert_eq!(decoded.len(), 1);
        assert_eq!((decoded[0].verifierId, &decoded[0].proof[..]), (SGX_RETH, &[7; 89][..]));
        // `abi.encode(subProofs)` starts with the array's offset.
        assert_eq!(U256::from_be_slice(&proof[..32]), U256::from(32));
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 4, "one submission, then three polls");
        assert!(seen.iter().all(|request| request.key.as_deref() == Some("key")));
        let body = seen[0].json();
        assert_eq!(body["proof_type"], "sgx");
        assert_eq!(body["job"]["schema"], SCHEMA);
    }

    #[tokio::test]
    async fn only_the_resource_limit_code_asks_for_a_shorter_range() {
        let batch = batch().await;
        for (code, expected) in [
            (Some("resource_limit"), ProofError::ResourceLimit),
            (Some("other"), ProofError::Temporary("Raiko2 task task_1 failed: RPC error".into())),
            (None, ProofError::Temporary("Raiko2 task task_1 failed: RPC error".into())),
        ] {
            let (url, _) = serve(move |request| {
                let data = match request.method.as_str() {
                    "POST" => json!({"task_id":"task_1","status":"registered"}),
                    _ => json!({"task_id":"task_1","status":"failed","error":"RPC error",
                        "etna":{"error_code":code}}),
                };
                (200, json!({"status":"ok","data":data}))
            })
            .await;
            assert_eq!(provider(url).prove(&batch).await, Err(expected));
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
        assert_eq!(seen.lock().unwrap().len(), 1);

        let (url, _) = serve(task(
            200,
            json!({"status":"ok","data":{"task_id":"task_1","status":"cancelled"}}),
        ))
        .await;
        assert!(matches!(provider(url).prove(&batch).await, Err(ProofError::Cancelled(_))));
    }
}
