//! Raiko2 SGX proofs: one compact range job per batch, submitted and polled to completion.
//! Raiko2 fetches the witnesses itself; this side checks only the returned signature.

use std::time::Duration;

use alloy::sol_types::SolValue;
use alloy_eips::eip4844::Blob;
use alloy_primitives::{Address, B256, Bytes, Signature, U256, keccak256};
use async_trait::async_trait;
use reqwest::{Method, StatusCode};
use serde::{Deserialize, Serialize};
use url::Url;

use crate::{
    proof::{ProofError, ProofProvider, ProofRequest},
    types::PreparedBatch,
};

/// The compact job schema of `POST /v4/proof/etna`.
const SCHEMA: &str = "raiko2-etna-host-request-v1";

/// Raw SGX proof length: 4-byte instance id, 20-byte address, 65-byte signature.
const SGX_PROOF_BYTES: usize = 89;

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
    /// The SGX child verifier whose signature domain the proof uses.
    pub sgx_verifier: Address,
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
    /// Endpoint, key and verifier.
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

    /// Return the HTTP status and the task in Raiko2's success envelope.
    async fn call(
        &self,
        method: Method,
        path: &str,
        body: Option<&serde_json::Value>,
    ) -> Result<(StatusCode, Task), ProofError> {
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
                Ok(Envelope { status: reply, data: Some(data), .. }) if reply == "ok" => {
                    Ok((status, data))
                }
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
    /// is retried unless its structured error identifies this job as too large.
    async fn prove(&self, request: &ProofRequest) -> Result<Bytes, ProofError> {
        let batch = &request.batch;
        let job = serde_json::json!({ "proof_type": "sgx", "job": host_request(batch)? });
        let (_, submitted) = self.call(Method::POST, "v4/proof/etna", Some(&job)).await?;
        let path = format!("v4/tasks/{}", submitted.task_id);
        loop {
            let (status, task) = self.call(Method::GET, &path, None).await?;
            let reason = || {
                format!(
                    "Raiko2 task {} {}: {}",
                    task.task_id,
                    task.status,
                    task.error.as_deref().unwrap_or_default()
                )
            };
            match task.status.as_str() {
                "completed" => return verify(batch, self.config.sgx_verifier, task),
                "cancelled" => return Err(ProofError::Cancelled(reason())),
                "failed"
                    if status == StatusCode::OK &&
                        task.task_id == submitted.task_id &&
                        task.etna.as_ref().is_some_and(|etna| {
                            etna.expected_statement_hash == batch.statement_hash &&
                                etna.error_code.as_deref() == Some("resource_limit")
                        }) =>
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
    /// The bare landing digest the proof signs.
    expected_statement_hash: B256,
    /// The backend failure code, absent on older Raiko2 versions.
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
fn host_request(batch: &PreparedBatch) -> Result<HostRequest<'_>, ProofError> {
    if batch.start_signal_service_witness.is_some() {
        return Err(ProofError::Rejected(
            "Raiko2 SGX cannot prove a first batch from a nonzero Etna start".into(),
        ));
    }
    let snapshot = &batch.snapshot;
    let input = &batch.input;
    let reference = batch.reference_hash().map_err(|e| ProofError::Rejected(e.to_string()))?;
    Ok(HostRequest {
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
            l1_reference_block_hash: reference,
            blob_hashes: &batch.blobs.versioned_hashes,
            cut_leaves: &batch.leaves,
        },
        original_blobs: batch.blobs.sidecar.blobs(),
        expected_statement_hash: batch.statement_hash,
    })
}

/// Check the task signs this batch's digest in `sgx_verifier`'s domain and wrap it as a
/// one-element `SubProof[]`. Instance registration is left to L1 gas estimation.
fn verify(batch: &PreparedBatch, sgx_verifier: Address, task: Task) -> Result<Bytes, ProofError> {
    let reject =
        |reason: &str| ProofError::Rejected(format!("Raiko2 task {}: {reason}", task.task_id));
    if task.etna.map(|etna| etna.expected_statement_hash) != Some(batch.statement_hash) {
        return Err(reject("proves another statement"));
    }
    let proof = task.proof.ok_or_else(|| reject("completed without a proof"))?;
    if proof.len() != SGX_PROOF_BYTES {
        return Err(reject("SGX proof is not 89 bytes"));
    }
    let instance = Address::from_slice(&proof[4..24]);
    let domain = keccak256(
        (
            B256::right_padding_from(b"VERIFY_PROOF"),
            U256::from(batch.snapshot.l2_chain_id),
            sgx_verifier,
            batch.statement_hash,
            instance,
        )
            .abi_encode(),
    );
    let signer = Signature::from_raw(&proof[24..])
        .and_then(|signature| signature.recover_address_from_prehash(&domain))
        .map_err(|_| reject("malformed SGX signature"))?;
    if signer != instance {
        return Err(reject("SGX signature is not the instance's in the configured verifier domain"));
    }
    Ok(vec![SubProof { verifierId: SGX_RETH, proof }].abi_encode().into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::runtime::request;
    use alloy::signers::{SignerSync, local::PrivateKeySigner};
    use std::sync::{Arc, Mutex};

    const VERIFIER: Address = Address::repeat_byte(0x3f);

    /// A raw 89-byte proof by `key` over the verifier domain of `digest`.
    fn sgx_proof(key: &PrivateKeySigner, batch: &PreparedBatch, digest: B256) -> Bytes {
        let domain = keccak256(
            (
                B256::right_padding_from(b"VERIFY_PROOF"),
                U256::from(batch.snapshot.l2_chain_id),
                VERIFIER,
                digest,
                key.address(),
            )
                .abi_encode(),
        );
        let signature = key.sign_hash_sync(&domain).unwrap();
        [&7u32.to_be_bytes()[..], key.address().as_slice(), &signature.as_bytes()].concat().into()
    }

    fn completed(batch: &PreparedBatch, proof: Bytes) -> Task {
        Task {
            task_id: "task_1".into(),
            status: "completed".into(),
            proof: Some(proof),
            error: None,
            etna: Some(TaskEtna {
                expected_statement_hash: batch.statement_hash,
                error_code: None,
            }),
        }
    }

    #[test]
    fn composes_a_verified_proof_and_rejects_every_mismatch() {
        let batch = request().batch;
        let key = PrivateKeySigner::random();
        let raw = sgx_proof(&key, &batch, batch.statement_hash);
        let composed = verify(&batch, VERIFIER, completed(&batch, raw.clone())).unwrap();
        let decoded = <Vec<SubProof>>::abi_decode(&composed).unwrap();
        assert_eq!(decoded.len(), 1);
        assert_eq!((decoded[0].verifierId, &decoded[0].proof), (SGX_RETH, &raw));
        // `abi.encode(subProofs)` starts with the array's offset.
        assert_eq!(U256::from_be_slice(&composed[..32]), U256::from(32));

        let mut task = completed(&batch, raw.clone());
        task.etna =
            Some(TaskEtna { expected_statement_hash: B256::repeat_byte(1), error_code: None });
        assert!(matches!(verify(&batch, VERIFIER, task), Err(ProofError::Rejected(_))));
        for bad in [
            sgx_proof(&key, &batch, B256::repeat_byte(1)),
            raw.slice(..88),
            [&raw[..4], Address::repeat_byte(9).as_slice(), &raw[24..]].concat().into(),
        ] {
            assert!(matches!(
                verify(&batch, VERIFIER, completed(&batch, bad)),
                Err(ProofError::Rejected(_))
            ));
        }
        assert!(matches!(
            verify(&batch, Address::repeat_byte(1), completed(&batch, raw)),
            Err(ProofError::Rejected(_))
        ));
    }

    #[test]
    fn host_request_matches_the_raiko2_schema() {
        let batch = request().batch;
        let json = serde_json::to_value(host_request(&batch).unwrap()).unwrap();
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
            serde_json::to_value(batch.reference_hash().unwrap()).unwrap()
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

    /// A recording Raiko2 stand-in answering via `respond(method, path)`.
    async fn serve(
        respond: impl Fn(&str, &str) -> (u16, serde_json::Value) + Send + Sync + 'static,
    ) -> (Url, Arc<Mutex<Vec<(String, String, Option<String>, Vec<u8>)>>>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        let respond = Arc::new(respond);
        tokio::spawn(async move {
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let (log, respond) = (log.clone(), respond.clone());
                tokio::spawn(async move {
                    let mut wire = Vec::new();
                    let mut block = [0u8; 65536];
                    let (head, body) = loop {
                        let read = stream.read(&mut block).await.unwrap();
                        if read == 0 {
                            return;
                        }
                        wire.extend_from_slice(&block[..read]);
                        let Some(end) = wire.windows(4).position(|w| w == b"\r\n\r\n") else {
                            continue;
                        };
                        let head = String::from_utf8(wire[..end].to_vec()).unwrap();
                        let length = head
                            .lines()
                            .find_map(|line| {
                                let (name, value) = line.split_once(':')?;
                                name.eq_ignore_ascii_case("content-length")
                                    .then(|| value.trim().parse::<usize>().unwrap())
                            })
                            .unwrap_or(0);
                        if wire.len() >= end + 4 + length {
                            break (head, wire[end + 4..end + 4 + length].to_vec());
                        }
                    };
                    let mut words = head.split_whitespace();
                    let (method, path) = (words.next().unwrap(), words.next().unwrap());
                    let key = head.lines().find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("x-api-key").then(|| value.trim().to_owned())
                    });
                    let (status, reply) = respond(method, path);
                    log.lock().unwrap().push((method.into(), path.into(), key, body));
                    let reply = reply.to_string();
                    let response = format!(
                        "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}",
                        reply.len()
                    );
                    stream.write_all(response.as_bytes()).await.unwrap();
                });
            }
        });
        (url, seen)
    }

    /// A batch outside the SGX profile is refused before anything is sent.
    #[test]
    fn sgx_refuses_the_first_batch_of_a_switching_network() {
        let mut batch = request().batch;
        batch.start_signal_service_witness = Some(abci::AccountWitness {
            address: Address::ZERO,
            nonce: 0,
            balance: U256::ZERO,
            storage_root: B256::ZERO,
            code_hash: B256::ZERO,
            account_proof: vec![],
            storage: vec![],
        });
        assert!(matches!(host_request(&batch), Err(ProofError::Rejected(_))));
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
            sgx_verifier: VERIFIER,
            poll_interval: Duration::from_millis(1),
            request_timeout: Duration::from_secs(5),
        })
        .unwrap()
    }

    #[tokio::test]
    async fn submits_once_then_polls_the_task_until_it_completes() {
        let request = request();
        let key = PrivateKeySigner::random();
        let raw = sgx_proof(&key, &request.batch, request.batch.statement_hash);
        let digest = request.batch.statement_hash;
        let polls = Arc::new(Mutex::new(0));
        let counter = polls.clone();
        let (url, seen) = serve(move |method, path| match (method, path) {
            ("POST", "/v4/proof/etna") => (
                200,
                serde_json::json!({"status":"ok","data":{"task_id":"task_1","status":"registered"}}),
            ),
            ("GET", "/v4/tasks/task_1") => {
                let mut polls = counter.lock().unwrap();
                *polls += 1;
                let status = if *polls < 3 { "proving" } else { "completed" };
                (
                    200,
                    serde_json::json!({"status":"ok","data":{
                        "task_id":"task_1","status":status,"proof":raw,"error":null,
                        "etna":{"expected_statement_hash":digest},
                    }}),
                )
            }
            other => panic!("unexpected request {other:?}"),
        })
        .await;
        let proof = provider(url).prove(&request).await.unwrap();
        let decoded = <Vec<SubProof>>::abi_decode(&proof).unwrap();
        assert_eq!(decoded[0].verifierId, SGX_RETH);
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 4, "one submission, then three polls");
        assert!(seen.iter().all(|(_, _, key, _)| key.as_deref() == Some("key")));
        let body: serde_json::Value = serde_json::from_slice(&seen[0].3).unwrap();
        assert_eq!(body["proof_type"], "sgx");
        assert_eq!(body["job"]["schema"], SCHEMA);
    }

    /// A failed range must be rebuilt, including its blobs and statement, before signing.
    #[tokio::test]
    async fn resource_limit_rebuilds_a_shorter_authenticated_prefix() {
        use crate::{
            batch::{BatchBuilder, BatchBuilderConfig, BatchSource},
            config::BatchPolicy,
            runner::{Runner, RunnerConfig, StepOutcome},
            test_utils::{
                consensus_mpt::{Fixture, MAX_BATCH_BLOCKS},
                runtime::limits,
            },
            tx::{LandingReceipt, LandingSender},
            types::{Limits, SidecarMode},
        };

        struct Sender(PreparedBatch);
        #[async_trait]
        impl LandingSender for Sender {
            fn sender(&self) -> Address {
                Address::ZERO
            }

            async fn land(
                &self,
                batch: &PreparedBatch,
                proof: &Bytes,
            ) -> crate::Result<LandingReceipt> {
                assert_eq!(batch, &self.0);
                assert!(!proof.is_empty());
                Ok(LandingReceipt {
                    transaction_hash: B256::repeat_byte(7),
                    block_number: 42,
                    block_hash: B256::repeat_byte(8),
                    success: true,
                })
            }
        }

        let source = Arc::new(Fixture::new(0, 12));
        let builder = |max_blocks| {
            BatchBuilder::new(
                source.clone(),
                source.clone(),
                BatchBuilderConfig {
                    params: source.params.clone(),
                    limits: Limits { max_blocks, ..limits() },
                    mode: SidecarMode::Eip4844,
                    max_batch_blocks: MAX_BATCH_BLOCKS,
                },
            )
            .unwrap()
        };
        let full = builder(12).prepare(source.snapshot.clone()).await.unwrap().unwrap().batch;
        let half = builder(6).prepare(source.snapshot.clone()).await.unwrap().unwrap().batch;
        let (first, second) = (full.statement_hash, half.statement_hash);
        assert_ne!(first, second);
        let proof = sgx_proof(&PrivateKeySigner::random(), &half, second);
        let task = Mutex::new(0);
        let (url, seen) = serve(move |method, path| {
            let data = match (method, path) {
                ("POST", "/v4/proof/etna") => {
                    let mut id = task.lock().unwrap();
                    *id += 1;
                    serde_json::json!({"task_id":id.to_string(),"status":"registered"})
                }
                ("GET", "/v4/tasks/1") => serde_json::json!({
                    "task_id":"1", "status":"failed", "error":"backend limit",
                    "etna":{"expected_statement_hash":first,"error_code":"resource_limit"},
                }),
                ("GET", "/v4/tasks/2") => serde_json::json!({
                    "task_id":"2", "status":"completed", "proof":proof,
                    "etna":{"expected_statement_hash":second},
                }),
                other => panic!("unexpected request {other:?}"),
            };
            (200, serde_json::json!({"status":"ok","data":data}))
        })
        .await;
        let mut runner = Runner::new(
            Arc::new(builder(12)),
            source.clone(),
            Arc::new(Sender(half)),
            Arc::new(provider(url)),
            RunnerConfig {
                batch_policy: BatchPolicy { min_blocks: 12, max_wait: Duration::from_secs(300) },
                poll_interval: Duration::from_millis(10),
                proof_timeout: Duration::from_secs(10),
                retry_max_delay: Duration::from_secs(1),
                confirmations: 1,
            },
        )
        .unwrap();
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 4);
        for (index, digest) in [(0, first), (2, second)] {
            let body: serde_json::Value = serde_json::from_slice(&seen[index].3).unwrap();
            assert_eq!(body["job"]["expected_statement_hash"], serde_json::json!(digest));
        }
    }

    #[tokio::test]
    async fn only_a_matching_typed_failure_can_shorten_the_range() {
        let request = request();
        let digest = request.batch.statement_hash;
        for (status, task, hash, code) in [
            (200, "expected", digest, None),
            (200, "expected", digest, Some("other")),
            (200, "different", digest, Some("resource_limit")),
            (200, "expected", B256::ZERO, Some("resource_limit")),
            (202, "expected", digest, Some("resource_limit")),
            (503, "expected", digest, Some("resource_limit")),
        ] {
            let (url, _) = serve(move |method, _| {
                let data = if method == "POST" {
                    serde_json::json!({"task_id":"expected","status":"registered"})
                } else {
                    serde_json::json!({"task_id":task, "status":"failed", "error":"resource_limit",
                        "etna":{"expected_statement_hash":hash, "error_code":code}})
                };
                (
                    if method == "POST" { 200 } else { status },
                    serde_json::json!({"status":"ok","data":data}),
                )
            })
            .await;
            assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Temporary(_))));
        }
    }

    #[tokio::test]
    async fn admission_refusals_are_final_and_task_failures_are_temporary() {
        let request = request();
        let refused = |status: u16| {
            move |method: &str, _: &str| {
                assert_eq!(method, "POST");
                (
                    status,
                    serde_json::json!({"status":"error","error":"invalid_request","message":"range too large"}),
                )
            }
        };
        let (url, _) = serve(refused(400)).await;
        let error = provider(url).prove(&request).await.unwrap_err();
        assert!(
            matches!(&error, ProofError::Rejected(m) if m.contains("range too large")),
            "{error}"
        );
        let (url, _) = serve(refused(503)).await;
        assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Temporary(_))));
        // A proxy's non-JSON refusal is classified by its status.
        let (url, _) = serve(|_, _| (401, serde_json::Value::String("<html>".into()))).await;
        assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Rejected(_))));

        let task = |status: u16, body: serde_json::Value| {
            move |method: &str, _: &str| match method {
                "POST" => (
                    200,
                    serde_json::json!({"status":"ok","data":{"task_id":"task_1","status":"registered"}}),
                ),
                _ => (status, body.clone()),
            }
        };
        let (url, _) =
            serve(task(404, serde_json::json!({"status":"error","error":"task_not_found"}))).await;
        assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Temporary(_))));

        // A redirect is not followed, so the key never reaches another origin.
        let (url, seen) = serve(|_, _| (307, serde_json::json!({"status":"error"}))).await;
        assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Temporary(_))));
        assert_eq!(seen.lock().unwrap().len(), 1);

        let (url, _) = serve(task(
            200,
            serde_json::json!({"status":"ok","data":{"task_id":"task_1","status":"cancelled"}}),
        ))
        .await;
        assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Cancelled(_))));

        // A failed task is retried: an outage fails it too.
        let (url, _) = serve(task(
            200,
            serde_json::json!({"status":"ok","data":{"task_id":"task_1","status":"failed","error":"RPC error"}}),
        ))
        .await;
        assert!(matches!(provider(url).prove(&request).await, Err(ProofError::Temporary(_))));
    }
}
