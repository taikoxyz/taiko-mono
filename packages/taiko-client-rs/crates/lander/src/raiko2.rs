//! Raiko2 SGX proofs: one compact range job per prepared batch, submitted to the main Raiko2
//! service and polled to completion. Raiko2 fetches every witness and checks the batch natively
//! before signing; this side only projects the batch and checks the returned signature.

use std::time::Duration;

use alloy::sol_types::SolValue;
use alloy_eips::eip4844::Blob;
use alloy_primitives::{Address, B256, Bytes, Signature, U256, keccak256};
use async_trait::async_trait;
use reqwest::{Method, StatusCode};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use url::Url;

use crate::{
    proof::{ProofError, ProofProvider, ProofRequest},
    types::PreparedBatch,
};

/// The compact job schema of `POST /v4/proof/etna`.
const SCHEMA: &str = "raiko2-etna-host-request-v1";

/// Length of a raw SGX proof: a 4-byte instance id, the 20-byte instance address and a 65-byte
/// signature.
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
    /// Build the HTTP client. Routes resolve below the URL's path, with or without its trailing
    /// slash.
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

    /// One Raiko2 call returning the `data` of its `{"status":"ok","data":...}` envelope.
    async fn call<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: Option<&serde_json::Value>,
    ) -> Result<T, ProofError> {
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
            return match serde_json::from_slice::<Envelope<T>>(&body) {
                Ok(Envelope { status, data: Some(data), .. }) if status == "ok" => Ok(data),
                _ => Err(ProofError::Temporary(format!("Raiko2 {path}: malformed reply"))),
            };
        }
        // The status classifies the failure, whatever the body: a proxy can answer with HTML.
        let detail = serde_json::from_slice::<Envelope<serde::de::IgnoredAny>>(&body)
            .map(|e| format!(": {} {}", e.error.unwrap_or_default(), e.message.unwrap_or_default()))
            .unwrap_or_default();
        let message = format!("Raiko2 {path}: HTTP {status}{detail}");
        // An admission refusal is final for this job; a lost task (a restarted in-memory
        // service) or an overloaded service is not.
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
    /// Submit (an identical repost reattaches to the same task) and poll until the task ends;
    /// the runner's proof deadline bounds the whole call. A failed task is retried: Raiko2 also
    /// fails a task on an RPC or witness outage, and its error does not say which.
    async fn prove(&self, request: &ProofRequest) -> Result<Bytes, ProofError> {
        let batch = &request.batch;
        check_profile(batch)?;
        let job = serde_json::json!({ "proof_type": "sgx", "job": host_request(batch)? });
        let submitted: Task = self.call(Method::POST, "v4/proof/etna", Some(&job)).await?;
        let path = format!("v4/tasks/{}", submitted.task_id);
        loop {
            let task: Task = self.call(Method::GET, &path, None).await?;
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

/// Raiko2's `LandStatementInput`: the snapshot's origin p plus the batch's public inputs.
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
    /// EL hash of the origin p.
    parent_hash: B256,
    /// Comet hash of the origin p.
    parent_comet_hash: B256,
    /// Deployment configuration hash.
    config_hash: B256,
    /// The seven `LandInput` words.
    input: Input,
    /// Hash of the reference header Q.
    l1_reference_block_hash: B256,
    /// Ordered blob versioned hashes.
    blob_hashes: &'a [B256],
    /// Forced-inclusion cursor at p.
    forced_inclusion_head_before: U256,
    /// Cut leaves of every height strictly inside the range.
    cut_leaves: &'a [B256],
}

/// `LandInput` in Raiko2's field names.
#[derive(Serialize)]
struct Input {
    /// Origin height p.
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
    /// Forced-inclusion cursor after h.
    forced_inclusion_head: U256,
}

/// Refuse a batch outside Raiko2's current SGX profile, which would fail as a task on every
/// attempt with an error that does not tell it from an outage. The profile proves no forced
/// inclusion: the range consumes none, and no anchor it covers queues an entry past its cursor.
/// It has no switching profile for a first batch from a nonzero start S.
fn check_profile(batch: &PreparedBatch) -> Result<(), ProofError> {
    let cursor = batch.snapshot.forced_inclusion_head;
    let refuse =
        |reason: String| ProofError::Rejected(format!("outside Raiko2's SGX profile: {reason}"));
    if batch.input.forcedInclusionHead != U256::from(cursor) {
        return Err(refuse("the range consumes a forced inclusion".into()));
    }
    if let Some(anchor) = batch.anchors.iter().find(|a| a.inbox.forced_inclusion_tail > cursor) {
        return Err(refuse(format!(
            "L1 anchor {} queues forced inclusions past cursor {cursor}",
            anchor.number
        )));
    }
    if batch.start_signal_service_witness.is_some() {
        return Err(refuse("a first batch from a nonzero Etna start".into()));
    }
    Ok(())
}

/// Project the batch onto Raiko2's compact job.
fn host_request(batch: &PreparedBatch) -> Result<HostRequest<'_>, ProofError> {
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
                forced_inclusion_head: input.forcedInclusionHead,
            },
            l1_reference_block_hash: reference,
            blob_hashes: &batch.blobs.versioned_hashes,
            forced_inclusion_head_before: U256::from(snapshot.forced_inclusion_head),
            cut_leaves: &batch.leaves,
        },
        original_blobs: batch.blobs.sidecar.blobs(),
        expected_statement_hash: batch.statement_hash,
    })
}

/// Check that the completed task signs this batch's digest in `sgx_verifier`'s domain, as
/// `SgxVerifier.verifyProof` does, and wrap it as a one-element `SubProof[]`. Whether the instance
/// is registered is left to L1, where gas estimation runs the real verifier.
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
            etna: Some(TaskEtna { expected_statement_hash: batch.statement_hash }),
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
        task.etna = Some(TaskEtna { expected_statement_hash: B256::repeat_byte(1) });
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
                "forced_inclusion_head_before",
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

    /// A Raiko2 stand-in: `respond(method, path)` gives each reply's status and JSON body. It
    /// records every request's method, path, `x-api-key` and body.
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
    fn batches_outside_the_sgx_profile_are_refused() {
        let batch = request().batch;
        check_profile(&batch).unwrap();
        let mut consumes = batch.clone();
        consumes.input.forcedInclusionHead += U256::from(1);
        let mut queued = batch.clone();
        queued.anchors[3].inbox.forced_inclusion_tail = batch.snapshot.forced_inclusion_head + 1;
        let mut switching = batch.clone();
        switching.start_signal_service_witness = Some(abci::AccountWitness {
            address: Address::ZERO,
            nonce: 0,
            balance: U256::ZERO,
            storage_root: B256::ZERO,
            code_hash: B256::ZERO,
            account_proof: vec![],
            storage: vec![],
        });
        for (batch, expected) in [
            (consumes, "consumes"),
            (queued, "queues forced inclusions"),
            (switching, "nonzero Etna start"),
        ] {
            let error = check_profile(&batch).unwrap_err();
            assert!(matches!(&error, ProofError::Rejected(m) if m.contains(expected)), "{error}");
        }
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
