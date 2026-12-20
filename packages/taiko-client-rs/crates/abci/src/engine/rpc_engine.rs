//! [`RpcEngine`]: the [`Engine`] trait over alethia-reth's JWT-authenticated Engine API and its
//! public JSON-RPC endpoint.

use std::{collections::HashMap, path::Path, time::Duration};

use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::Header;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_json_rpc::{Id, RequestPacket, Response, ResponsePacket, ResponsePayload};
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::{
    Provider, RootProvider,
    transport::{RpcError, TransportError},
};
use alloy_rlp::Decodable;
use alloy_rpc_types_engine::{
    ExecutionPayloadV4, ForkchoiceState, ForkchoiceUpdated, PayloadStatus, PayloadStatusEnum,
};
use async_trait::async_trait;
use rpc::{
    RpcClientError,
    auth::EngineClient,
    client::{
        build_jwt_http_provider, connect_http_with_timeout, http_timeout_for, read_jwt_secret,
    },
};
use tower::{Service, ServiceExt};
use url::Url;

use super::{Engine, EngineError, PayloadVerdict, block_from_payload, rebuild_attributes};
use crate::envelope::ExecutionBlock;

/// Pinned Reth's explicit body-history pruning error; unrelated RPC failures are not pruning.
const PRUNED_BODY_CODE: i64 = 4444;
/// Local capacity bound above the pinned EL's header encoding, checked before RLP decoding.
const MAX_RAW_HEADER_BYTES: usize = 1 << 20;

/// Whether an ordinary body-dependent eth_getBlock call explicitly reported pruned history.
fn pruned_body(error: &TransportError) -> bool {
    matches!(error, RpcError::ErrorResp(payload) if payload.code == PRUNED_BODY_CODE)
}

/// Sanitizes public recovery reads while preserving malformed-response integrity failures.
fn recovery_read_error(error: TransportError) -> EngineError {
    match error {
        RpcError::DeserError { .. } => EngineError::BadReply("malformed recovery EL read".into()),
        _ => EngineError::Transport("recovery EL read unavailable".into()),
    }
}

/// [`Engine`] over alethia-reth's JSON-RPC endpoints.
#[derive(Clone, Debug)]
pub struct RpcEngine {
    /// Public L2 JSON-RPC provider (`eth_getBlockByNumber`).
    l2: RootProvider,
    /// The public endpoint's flag label, safe to include in errors and Debug output.
    l2_endpoint: String,
    /// Engine API client over the JWT-authenticated endpoint.
    auth: EngineClient,
    /// The authenticated endpoint's flag label, safe to include in errors and Debug output.
    auth_endpoint: String,
}

impl RpcEngine {
    /// Reads the EL's header-only index when a body-dependent lookup is unavailable (pruned
    /// imported ancestors); needs `debug_getRawHeader`.
    async fn raw_header(
        &self,
        selector: serde_json::Value,
        expected_number: Option<u64>,
        expected_hash: Option<B256>,
    ) -> Result<Option<Header>, EngineError> {
        let raw: Option<Bytes> =
            match self.l2.raw_request("debug_getRawHeader".into(), (selector,)).await {
                Ok(raw) => raw,
                Err(RpcError::ErrorResp(payload))
                    if matches!(payload.code, -32601 | -32004 | -32001) =>
                {
                    return Ok(None)
                }
                Err(error) => {
                    let call = format!("debug_getRawHeader at {}", self.l2_endpoint);
                    return Err(match transport_error(call.clone(), error) {
                        EngineError::Transport(_) => {
                            EngineError::Transport(format!("{call}: unavailable"))
                        }
                        EngineError::ErrorReply { code, .. } => EngineError::ErrorReply {
                            call,
                            code,
                            message: "raw header read failed".into(),
                        },
                        _ => EngineError::BadReply(format!("{call}: malformed reply")),
                    });
                }
            };
        let Some(raw) = raw else {
            return Ok(None);
        };
        if raw.len() > MAX_RAW_HEADER_BYTES {
            return Err(EngineError::BadReply("raw EL header exceeds local capacity".into()));
        }
        let mut remaining = raw.as_ref();
        let header = Header::decode(&mut remaining)
            .map_err(|_| EngineError::BadReply("malformed raw EL header RLP".into()))?;
        if !remaining.is_empty() || alloy_rlp::encode(&header).as_slice() != raw.as_ref() {
            return Err(EngineError::BadReply("noncanonical or trailing raw EL header RLP".into()));
        }
        if let Some(requested) = expected_number &&
            header.number != requested
        {
            return Err(EngineError::HeaderNumberMismatch { requested, got: header.number });
        }
        if let Some(expected) = expected_hash &&
            header.hash_slow() != expected
        {
            return Err(EngineError::BlockHashMismatch { expected, computed: header.hash_slow() });
        }
        Ok(Some(header))
    }

    /// Connects to the public endpoint `l2_http` and the Engine API endpoint `l2_auth` (JWT from
    /// `jwt_secret`). `l2_auth` must be plain `http`: the JWT client speaks no TLS. Each HTTP
    /// request times out after [`http_timeout_for`]`(call_timeout)`, never short of the call.
    pub fn new(
        l2_http: Url,
        l2_auth: Url,
        jwt_secret: &Path,
        call_timeout: Duration,
    ) -> Result<Self, EngineError> {
        let scheme_error = |flag: &str, url: &Url, want: &str| {
            EngineError::Setup(format!(
                "{flag}: unsupported URL scheme `{}` (want {want})",
                url.scheme()
            ))
        };
        if !matches!(l2_http.scheme(), "http" | "https") {
            return Err(scheme_error("l2.http", &l2_http, "http or https"));
        }
        if l2_auth.scheme() != "http" {
            return Err(scheme_error(
                "l2.auth",
                &l2_auth,
                "http: the JWT-authenticated Engine API client speaks plain HTTP only",
            ));
        }
        let secret = read_jwt_secret(jwt_secret).ok_or_else(|| {
            EngineError::Setup(format!(
                "cannot read a hex JWT secret from {}",
                jwt_secret.display()
            ))
        })?;
        let timeout = http_timeout_for(call_timeout);
        let (l2_endpoint, auth_endpoint) = ("l2.http".to_owned(), "l2.auth".to_owned());
        Ok(Self::from_parts(
            connect_http_with_timeout(l2_http, timeout),
            l2_endpoint,
            build_jwt_http_provider(l2_auth, secret, timeout),
            auth_endpoint,
        ))
    }

    /// Wraps already-built providers; the caller supplies the transport trust boundary.
    pub fn from_parts(
        l2: RootProvider,
        l2_endpoint: String,
        auth: RootProvider,
        auth_endpoint: String,
    ) -> Self {
        Self { l2, l2_endpoint, auth: EngineClient::new(auth), auth_endpoint }
    }

    /// The failed Engine API call `method` as an [`EngineError`] ([`client_error`]).
    fn auth_error(&self, method: &str, err: RpcClientError) -> EngineError {
        client_error(format!("{method} at {}", self.auth_endpoint), err)
    }

    /// `engine_forkchoiceUpdatedV4` with `attrs` on `parent_hash` (must answer `VALID` with a
    /// payload id), then `engine_getPayloadV6`. Returns the payload and the attributes' root,
    /// which the envelope does not carry.
    async fn build_payload(
        &self,
        parent_hash: B256,
        attrs: TaikoPayloadAttributes,
    ) -> Result<(ExecutionPayloadV4, B256), EngineError> {
        let root = attrs
            .payload_attributes
            .parent_beacon_block_root
            .ok_or(EngineError::NotEtnaShaped("parent_beacon_block_root"))?;
        let state = ForkchoiceState {
            head_block_hash: parent_hash,
            safe_block_hash: B256::ZERO,
            finalized_block_hash: B256::ZERO,
        };
        let updated = match self.auth.engine_forkchoice_updated_v4(state, Some(attrs)).await {
            Ok(updated) => updated,
            Err(error) => self.repaired_reply::<ForkchoiceUpdated>(
                "engine_forkchoiceUpdatedV4",
                error,
                Some("payloadStatus"),
            )?,
        };
        let payload_id = match (updated.payload_status.status, updated.payload_id) {
            (PayloadStatusEnum::Valid, Some(id)) => id,
            (status, _) => return Err(EngineError::BuildNotStarted(verdict(status))),
        };
        let envelope = self
            .auth
            .engine_get_payload_v6(payload_id)
            .await
            .map_err(|e| self.auth_error("engine_getPayloadV6", e))?;
        Ok((envelope.execution_payload, root))
    }

    /// Accepts a reply alloy refused only when it is an `INVALID` status without diagnostic text
    /// ([`repair_invalid`]); otherwise returns `err` as an integrity error.
    fn repaired_reply<T: serde::de::DeserializeOwned>(
        &self,
        method: &str,
        err: RpcClientError,
        status_key: Option<&str>,
    ) -> Result<T, EngineError> {
        if let RpcClientError::Rpc(RpcError::DeserError { text, .. }) = &err &&
            let Some(reply) = repair_invalid(text, status_key)
        {
            return Ok(reply);
        }
        Err(self.auth_error(method, err))
    }
}

/// `text` decoded strictly as `T` after filling in an omitted or `null` `validationError` of an
/// `INVALID` status, which alloy requires. `status_key` names the status field (`None`: the
/// reply is the status). `None` for any other status or if it still does not decode.
fn repair_invalid<T: serde::de::DeserializeOwned>(
    text: &str,
    status_key: Option<&str>,
) -> Option<T> {
    let mut reply: serde_json::Value = serde_json::from_str(text).ok()?;
    let status = match status_key {
        Some(key) => reply.get_mut(key)?,
        None => &mut reply,
    }
    .as_object_mut()?;
    if status.get("status")?.as_str()? != "INVALID" ||
        status.get("validationError").is_some_and(|reason| !reason.is_null())
    {
        return None;
    }
    status.insert("validationError".into(), serde_json::Value::String("INVALID".into()));
    serde_json::from_value(reply).ok()
}

/// How many characters of a non-JSON reply body an [`EngineError::Transport`] quotes.
const BODY_EXCERPT_CHARS: usize = 120;

/// A failed JSON-RPC exchange as an [`EngineError`]: transport failures and non-JSON bodies are
/// [`EngineError::Transport`], an error object [`EngineError::ErrorReply`], anything else
/// [`EngineError::BadReply`].
fn transport_error(call: String, err: TransportError) -> EngineError {
    match err {
        RpcError::Transport(kind) => EngineError::Transport(format!("{call}: {kind}")),
        RpcError::ErrorResp(payload) => {
            EngineError::ErrorReply { call, code: payload.code, message: payload.message.into() }
        }
        RpcError::DeserError { err, text }
            if serde_json::from_str::<serde::de::IgnoredAny>(&text).is_err() =>
        {
            let excerpt: String = text.chars().take(BODY_EXCERPT_CHARS).collect();
            EngineError::Transport(format!("{call}: the reply is not JSON ({err}): {excerpt:?}"))
        }
        other => EngineError::BadReply(format!("{call}: {other}")),
    }
}

/// [`transport_error`] for [`RpcClientError`]; local failures are [`EngineError::BadReply`].
fn client_error(call: String, err: RpcClientError) -> EngineError {
    match err {
        RpcClientError::Rpc(err) => transport_error(call, err),
        other => EngineError::BadReply(format!("{call}: {other}")),
    }
}

/// Maps an Engine API status to a [`PayloadVerdict`]; `ACCEPTED` reads as `SYNCING`.
fn verdict(status: PayloadStatusEnum) -> PayloadVerdict {
    match status {
        PayloadStatusEnum::Valid => PayloadVerdict::Valid,
        // An empty `validationError` reads as the bare status, like an omitted one.
        PayloadStatusEnum::Invalid { validation_error } if validation_error.is_empty() => {
            PayloadVerdict::Invalid("INVALID".into())
        }
        PayloadStatusEnum::Invalid { validation_error } => {
            PayloadVerdict::Invalid(validation_error)
        }
        PayloadStatusEnum::Syncing | PayloadStatusEnum::Accepted => PayloadVerdict::Syncing,
    }
}

#[async_trait]
impl Engine for RpcEngine {
    async fn check_capabilities(&self) -> Result<(), EngineError> {
        self.auth.check_engine_capabilities().await.map_err(|e| match e {
            RpcClientError::EngineMethodsUnsupported { .. } => {
                EngineError::Setup(format!("{}: {e}", self.auth_endpoint))
            }
            e => self.auth_error("engine_exchangeCapabilities", e),
        })
    }

    /// [`RpcEngine::build_payload`], rebuilt with [`block_from_payload`]; the block access list
    /// is dropped.
    async fn build_block(
        &self,
        parent_hash: B256,
        attrs: TaikoPayloadAttributes,
    ) -> Result<ExecutionBlock, EngineError> {
        let (payload, root) = self.build_payload(parent_hash, attrs).await?;
        block_from_payload(&payload, root)
    }

    /// Rebuilds `block` from [`rebuild_attributes`] to learn its block access list, then sends
    /// the rebuilt payload to `engine_newPayloadV5` ([`repair_invalid`] applies). A build status
    /// other than `VALID` is the verdict, and so is a rebuild that differs from `block`. A
    /// retryable error reply to the rebuild is [`EngineError::RebuildRefused`].
    async fn new_payload(&self, block: &ExecutionBlock) -> Result<PayloadVerdict, EngineError> {
        let attrs = rebuild_attributes(block)?;
        let (payload, root) = match self.build_payload(block.header.parent_hash, attrs).await {
            Ok(built) => built,
            Err(EngineError::BuildNotStarted(
                status @ (PayloadVerdict::Invalid(_) | PayloadVerdict::Syncing),
            )) => return Ok(status),
            Err(error @ EngineError::ErrorReply { .. }) if error.is_retryable() => {
                return Err(EngineError::RebuildRefused(Box::new(error)));
            }
            Err(error) => return Err(error),
        };
        let rebuilt = block_from_payload(&payload, root)?;
        if rebuilt != *block {
            return Ok(PayloadVerdict::Invalid(format!(
                "block {} differs from its rebuild {} from the same inputs",
                block.header.hash_slow(),
                rebuilt.header.hash_slow()
            )));
        }
        match self.auth.engine_new_payload_v5(&payload, root).await {
            Ok(status) => Ok(verdict(status.status)),
            Err(e) => self
                .repaired_reply::<PayloadStatus>("engine_newPayloadV5", e, None)
                .map(|status| verdict(status.status)),
        }
    }

    /// `engine_forkchoiceUpdatedV4` without attributes ([`repair_invalid`] applies).
    async fn forkchoice(
        &self,
        head: B256,
        safe: B256,
        finalized: B256,
    ) -> Result<PayloadVerdict, EngineError> {
        let state = ForkchoiceState {
            head_block_hash: head,
            safe_block_hash: safe,
            finalized_block_hash: finalized,
        };
        match self.auth.engine_forkchoice_updated_v4(state, None).await {
            Ok(updated) => Ok(verdict(updated.payload_status.status)),
            Err(e) => self
                .repaired_reply::<ForkchoiceUpdated>(
                    "engine_forkchoiceUpdatedV4",
                    e,
                    Some("payloadStatus"),
                )
                .map(|updated| verdict(updated.payload_status.status)),
        }
    }

    /// Reads the finalized boundary without sending any Engine API mutation.
    async fn finalized_header(&self) -> Result<Option<Header>, EngineError> {
        tokio::time::timeout(Duration::from_secs(10), async {
            let block = match self.l2.get_block_by_number(BlockNumberOrTag::Finalized).await {
                Ok(Some(block)) => block,
                Ok(None) => {
                    return self.raw_header(serde_json::json!("finalized"), None, None).await
                }
                Err(error) if pruned_body(&error) => {
                    return self.raw_header(serde_json::json!("finalized"), None, None).await
                }
                Err(error) => return Err(recovery_read_error(error)),
            };
            let (header, reported) = (block.header.inner, block.header.hash);
            let computed = header.hash_slow();
            if computed != reported {
                return Err(EngineError::HeaderHashMismatch {
                    number: header.number,
                    reported,
                    computed,
                });
            }
            Ok(Some(header))
        })
        .await
        .map_err(|_| EngineError::Transport("finalized EL header read deadline".into()))?
    }

    /// Checks hash-pinned historical state without building or changing forkchoice.
    async fn historical_state_available(&self, hash: B256) -> Result<bool, EngineError> {
        tokio::time::timeout(Duration::from_secs(10), async {
            let header = match self.l2.get_block_by_hash(hash).await {
                Ok(Some(block)) => {
                    let computed = block.header.inner.hash_slow();
                    if computed != hash || block.header.hash != hash {
                        return Err(EngineError::BlockHashMismatch { expected: hash, computed });
                    }
                    Some(block.header.inner)
                }
                Ok(None) => self.raw_header(serde_json::json!(hash), None, Some(hash)).await?,
                Err(error) if pruned_body(&error) => {
                    self.raw_header(serde_json::json!(hash), None, Some(hash)).await?
                }
                Err(error) => return Err(recovery_read_error(error)),
            };
            if header.is_none() {
                return Ok(false);
            }
            self.l2
                .get_balance(Address::ZERO)
                .block_id(BlockId::hash_canonical(hash))
                .await
                .map_err(recovery_read_error)?;
            Ok(true)
        })
        .await
        .map_err(|_| EngineError::Transport("historical EL state read deadline".into()))?
    }

    /// Fetches the hash-pinned EIP-1967 slot and verifies its account and storage MPT proofs.
    async fn proxy_implementation(
        &self,
        proxy: Address,
        hash: B256,
        state_root: B256,
    ) -> Result<Option<Address>, EngineError> {
        let slot = crate::switch::IMPLEMENTATION_SLOT;
        let response = self
            .l2
            .get_proof(proxy, vec![slot])
            .block_id(BlockId::hash_canonical(hash))
            .await
            .map_err(recovery_read_error)?;
        if response.address != proxy {
            return Err(EngineError::BadReply("proxy proof names another account".into()));
        }
        let witness = crate::types::AccountWitness {
            address: response.address,
            nonce: response.nonce,
            balance: response.balance,
            storage_root: response.storage_hash,
            code_hash: response.code_hash,
            account_proof: response.account_proof,
            storage: response
                .storage_proof
                .into_iter()
                .map(|proof| crate::types::StorageProof {
                    slot: proof.key.as_b256(),
                    value: proof.value,
                    proof: proof.proof,
                })
                .collect(),
        };
        let verified = crate::l1::mpt::verify_account_witness(state_root, &witness, &[slot])
            .map_err(|error| {
                EngineError::BadReply(format!("invalid proxy implementation proof: {error}"))
            })?;
        let value = verified.get(slot).expect("verified implementation slot");
        if value >> 160 != alloy_primitives::U256::ZERO {
            return Err(EngineError::BadReply(
                "proxy implementation has nonzero address padding".into(),
            ));
        }
        Ok(Some(Address::from_word(B256::from(value))))
    }

    /// One JSON-RPC batch of `eth_getStorageAt` at `{blockHash, requireCanonical: true}`, matched
    /// by request id. A wrong-shaped answer is [`EngineError::BadReply`]; any JSON-RPC error or
    /// transport failure is [`EngineError::Transport`].
    async fn storage_at(
        &self,
        address: Address,
        slots: &[B256],
        hash: B256,
    ) -> Result<Vec<U256>, EngineError> {
        if slots.is_empty() {
            return Ok(Vec::new());
        }
        let call = format!("eth_getStorageAt at {}", self.l2_endpoint);
        let client = self.l2.client();
        let at = BlockId::hash_canonical(hash);
        let requests = slots
            .iter()
            .map(|slot| client.make_request("eth_getStorageAt", (address, *slot, at)).serialize())
            .collect::<Result<Vec<_>, _>>()
            .map_err(|error| EngineError::BadReply(format!("{call}: {error}")))?;
        let ids: Vec<Id> = requests.iter().map(|request| request.id().clone()).collect();
        let mut transport = client.transport().clone();
        let reply = async { transport.ready().await?.call(RequestPacket::Batch(requests)).await }
            .await
            .map_err(|error| transport_error(call.clone(), error))?;
        let replies = match reply {
            ResponsePacket::Batch(replies) => replies,
            ResponsePacket::Single(Response {
                payload: ResponsePayload::Failure(error), ..
            }) => {
                return Err(EngineError::Transport(format!(
                    "{call}: the batch at {hash} answered JSON-RPC error {}: {}",
                    error.code, error.message
                )))
            }
            ResponsePacket::Single(_) => {
                return Err(EngineError::BadReply(format!(
                    "{call}: one reply for a batch of {}",
                    ids.len()
                )))
            }
        };
        if replies.len() != ids.len() {
            return Err(EngineError::BadReply(format!(
                "{call}: {} replies for {} requests",
                replies.len(),
                ids.len()
            )));
        }
        let mut by_id = HashMap::with_capacity(replies.len());
        for reply in replies {
            if by_id.insert(reply.id, reply.payload).is_some() {
                return Err(EngineError::BadReply(format!("{call}: two replies share an id")));
            }
        }
        ids.iter()
            .zip(slots)
            .map(|(id, slot)| match by_id.remove(id) {
                Some(ResponsePayload::Success(value)) => serde_json::from_str::<B256>(value.get())
                    .map(|word| U256::from_be_bytes(word.0))
                    .map_err(|error| {
                        EngineError::BadReply(format!(
                            "{call}: slot {slot} is no 32-byte word: {error}"
                        ))
                    }),
                Some(ResponsePayload::Failure(error)) => Err(EngineError::Transport(format!(
                    "{call}: slot {slot} at {hash} answered JSON-RPC error {}: {}",
                    error.code, error.message
                ))),
                None => Err(EngineError::BadReply(format!("{call}: no reply for slot {slot}"))),
            })
            .collect()
    }

    /// `eth_getBlockByNumber(number)` on the public endpoint, checked for hash and number.
    async fn header_by_number(&self, number: u64) -> Result<Option<Header>, EngineError> {
        let block = match self.l2.get_block_by_number(number.into()).await {
            Ok(Some(block)) => block,
            Ok(None) => {
                return self
                    .raw_header(
                        serde_json::json!(BlockNumberOrTag::Number(number)),
                        Some(number),
                        None,
                    )
                    .await
            }
            Err(error) if pruned_body(&error) => {
                return self
                    .raw_header(
                        serde_json::json!(BlockNumberOrTag::Number(number)),
                        Some(number),
                        None,
                    )
                    .await
            }
            Err(error) => {
                return Err(transport_error(
                    format!("eth_getBlockByNumber({number}) at {}", self.l2_endpoint),
                    error,
                ))
            }
        };
        let (header, reported) = (block.header.inner, block.header.hash);
        let computed = header.hash_slow();
        if computed != reported {
            return Err(EngineError::HeaderHashMismatch { number, reported, computed });
        }
        if header.number != number {
            return Err(EngineError::HeaderNumberMismatch { requested: number, got: header.number });
        }
        Ok(Some(header))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rules::{ExpectedHeader, payload_attributes};
    use alloy_primitives::U256;
    use alloy_provider::ProviderBuilder;
    use alloy_transport::mock::Asserter;
    use rpc::auth::REQUIRED_ENGINE_METHODS;
    use serde_json::{Value, json};

    /// alethia-reth's `engine_getPayloadV6` output for devnet block 1 (see `convert` tests).
    const GOLDEN: &str = include_str!("testdata/etna_block_1.json");
    /// An anvil `eth_getBlockByNumber` result, used as a generic block for header reads.
    const ANVIL: &str = include_str!("../l1/testdata/anvil_get_proof.json");

    const L2: &str = "http://l2-http.test/";
    const AUTH: &str = "http://l2-auth.test/";

    struct Mocked {
        engine: RpcEngine,
        l2: Asserter,
        auth: Asserter,
    }

    fn mocked() -> Mocked {
        let (l2, auth) = (Asserter::new(), Asserter::new());
        let engine = RpcEngine::from_parts(
            ProviderBuilder::default().connect_mocked_client(l2.clone()),
            L2.to_string(),
            ProviderBuilder::default().connect_mocked_client(auth.clone()),
            AUTH.to_string(),
        );
        Mocked { engine, l2, auth }
    }

    fn golden() -> Value {
        serde_json::from_str(GOLDEN).expect("fixture is JSON")
    }

    fn golden_root() -> B256 {
        serde_json::from_value(golden()["parentBeaconBlockRoot"].clone()).unwrap()
    }

    fn golden_payload() -> ExecutionPayloadV4 {
        serde_json::from_value(golden()["executionPayload"].clone()).unwrap()
    }

    /// The golden payload's execution fields.
    fn golden_v1() -> alloy_rpc_types_engine::ExecutionPayloadV1 {
        golden_payload().payload_inner.payload_inner.payload_inner
    }

    /// The `engine_getPayloadV6` envelope around the golden payload.
    fn golden_envelope() -> Value {
        json!({
            "executionPayload": golden()["executionPayload"],
            "blockValue": golden()["blockValue"],
            "blobsBundle": { "commitments": [], "proofs": [], "blobs": [] },
            "shouldOverrideBuilder": false,
            "executionRequests": [],
        })
    }

    fn golden_block() -> ExecutionBlock {
        block_from_payload(&golden_payload(), golden_root()).expect("golden block")
    }

    /// Build attributes for the golden block's height carrying `root`.
    fn attrs(root: B256) -> TaikoPayloadAttributes {
        let p = golden_v1();
        payload_attributes(
            &ExpectedHeader {
                number: p.block_number,
                parent_hash: p.parent_hash,
                timestamp: p.timestamp,
                beneficiary: p.fee_recipient,
                extra_data: crate::test_utils::extra_data(0, 1),
                parent_beacon_block_root: root,
                gas_limit: p.gas_limit,
                base_fee: u64::try_from(p.base_fee_per_gas).unwrap(),
                mix_hash: p.prev_randao,
            },
            B256::repeat_byte(0x11),
            None,
        )
    }

    fn status(status: &str, validation_error: Option<&str>) -> Value {
        json!({
            "status": status,
            "latestValidHash": B256::repeat_byte(0x01),
            "validationError": validation_error,
        })
    }

    fn fcu(status_value: Value, payload_id: Option<&str>) -> Value {
        json!({ "payloadStatus": status_value, "payloadId": payload_id })
    }

    /// Queues the build half of a golden `new_payload`: the FCU and the rebuilt envelope.
    fn push_rebuild(auth: &Asserter) {
        auth.push_success(&fcu(status("VALID", None), Some("0x0000000000000001")));
        auth.push_success(&golden_envelope());
    }

    /// Answers one JSON-RPC request per connection with `results` in order; returns the endpoint
    /// and the request bodies.
    async fn record_rpcs(results: Vec<Value>) -> (Url, tokio::task::JoinHandle<Vec<Value>>) {
        let (url, mut next) = answer_rpc_with(results.len()).await;
        let bodies = tokio::spawn(async move {
            let mut bodies = Vec::new();
            for result in results {
                let (body, reply) = next.recv().await.expect("one request per result");
                reply.send(json!({"jsonrpc":"2.0","id":body["id"],"result":result})).unwrap();
                bodies.push(body);
            }
            bodies
        });
        (url, bodies)
    }

    /// Serves `count` connections, one request each, answered through the returned channel.
    async fn answer_rpc_with(
        count: usize,
    ) -> (Url, tokio::sync::mpsc::Receiver<(Value, tokio::sync::oneshot::Sender<Value>)>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
        let (requests, received) = tokio::sync::mpsc::channel(1);
        tokio::spawn(async move {
            for _ in 0..count {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                let body = loop {
                    let mut buf = [0u8; 4096];
                    let n = socket.read(&mut buf).await.unwrap();
                    assert_ne!(n, 0);
                    request.extend_from_slice(&buf[..n]);
                    if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                        let head = String::from_utf8_lossy(&request[..end]).to_lowercase();
                        let len = head
                            .lines()
                            .find_map(|l| l.strip_prefix("content-length:"))
                            .unwrap()
                            .trim()
                            .parse::<usize>()
                            .unwrap();
                        if request.len() >= end + 4 + len {
                            break serde_json::from_slice::<Value>(&request[end + 4..end + 4 + len])
                                .unwrap();
                        }
                    }
                };
                let (reply, answer) = tokio::sync::oneshot::channel::<Value>();
                requests.send((body, reply)).await.unwrap();
                let response = answer.await.unwrap().to_string();
                socket
                    .write_all(
                        format!(
                            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n\
                             content-length: {}\r\nconnection: close\r\n\r\n{response}",
                            response.len()
                        )
                        .as_bytes(),
                    )
                    .await
                    .unwrap();
            }
        });
        (url, received)
    }

    /// Answers one JSON-RPC request on a local port; returns the endpoint and the request body.
    async fn answer_rpc(
        answer: impl FnOnce(&Value) -> Value + Send + 'static,
    ) -> (Url, tokio::task::JoinHandle<Value>) {
        let (url, mut next) = answer_rpc_with(1).await;
        let body = tokio::spawn(async move {
            let (body, reply) = next.recv().await.expect("one request");
            reply.send(answer(&body)).unwrap();
            body
        });
        (url, body)
    }

    /// Import rebuilds the block on its parent from its own inputs, then sends the rebuilt
    /// payload, block access list included, with the standard Amsterdam arguments.
    #[tokio::test]
    async fn new_payload_rebuilds_the_block_and_sends_the_amsterdam_payload() {
        let (url, requests) = record_rpcs(vec![
            fcu(status("VALID", None), Some("0x0000000000000007")),
            golden_envelope(),
            status("VALID", None),
        ])
        .await;
        let block = golden_block();
        assert_eq!(over_http(&url).new_payload(&block).await, Ok(PayloadVerdict::Valid));
        let requests = requests.await.unwrap();
        let [build, get, import] = &requests[..] else { panic!("three requests") };

        assert_eq!(build["method"], "engine_forkchoiceUpdatedV4");
        let p = golden_v1();
        assert_eq!(
            build["params"][0],
            json!({
                "headBlockHash": p.parent_hash,
                "safeBlockHash": B256::ZERO,
                "finalizedBlockHash": B256::ZERO,
            })
        );
        let sent = &build["params"][1];
        assert_eq!(sent, &serde_json::to_value(rebuild_attributes(&block).unwrap()).unwrap());
        assert_eq!(sent["slotNumber"], json!("0x1"));
        assert_eq!(sent["targetGasLimit"], json!(format!("{:#x}", p.gas_limit)));
        assert_eq!(sent["parentBeaconBlockRoot"], json!(golden_root()));
        assert!(sent["blockMetadata"]["txList"].is_string(), "a given-list build: {sent}");
        assert_eq!(build["params"].as_array().map(Vec::len), Some(2), "no custody columns");

        assert_eq!(get["method"], "engine_getPayloadV6");
        assert_eq!(get["params"], json!(["0x0000000000000007"]));

        assert_eq!(import["method"], "engine_newPayloadV5");
        assert_eq!(import["params"], json!([golden()["executionPayload"], [], golden_root(), []]));
        assert!(import["params"][0]["blockAccessList"].is_string());
    }

    /// A rebuild that differs from the block is the verdict: the block is not what its own
    /// inputs execute to, so nothing is imported.
    #[tokio::test]
    async fn new_payload_rejects_a_block_its_rebuild_contradicts() {
        type Mutation = fn(&mut Header);
        let cases: [Mutation; 3] = [
            |h| h.gas_used += 1,
            |h| h.state_root = B256::repeat_byte(0xee),
            |h| h.block_access_list_hash = Some(B256::repeat_byte(0xba)),
        ];
        for mutate in cases {
            let m = mocked();
            push_rebuild(&m.auth);
            let mut block = golden_block();
            mutate(&mut block.header);
            let verdict = m.engine.new_payload(&block).await;
            let Ok(PayloadVerdict::Invalid(reason)) = &verdict else { panic!("{verdict:?}") };
            assert!(reason.contains(&golden_v1().block_hash.to_string()), "{reason}");
        }
    }

    /// The rebuild's FCU status is the verdict when the EL cannot build on the parent.
    #[tokio::test]
    async fn new_payload_takes_a_failed_rebuild_status_as_the_verdict() {
        for (reply, expected) in [
            (fcu(status("SYNCING", None), None), Ok(PayloadVerdict::Syncing)),
            (fcu(status("ACCEPTED", None), None), Ok(PayloadVerdict::Syncing)),
            (
                fcu(status("INVALID", Some("invalid parent")), None),
                Ok(PayloadVerdict::Invalid("invalid parent".into())),
            ),
            (fcu(status("INVALID", None), None), Ok(PayloadVerdict::Invalid("INVALID".into()))),
            (
                fcu(status("VALID", None), None),
                Err(EngineError::BuildNotStarted(PayloadVerdict::Valid)),
            ),
        ] {
            let m = mocked();
            m.auth.push_success(&reply);
            assert_eq!(m.engine.new_payload(&golden_block()).await, expected, "{reply}");
        }
    }

    /// The test word at `slot`: the slot with its top byte set, so every bit is significant.
    fn word_at(slot: B256) -> B256 {
        let mut word = slot;
        word.0[0] = 0xff;
        word
    }

    /// Answers each request of a batch with [`word_at`] its slot, in reverse order.
    fn reversed_words(batch: &Value) -> Vec<Value> {
        batch
            .as_array()
            .expect("a batch")
            .iter()
            .rev()
            .map(|request| {
                let slot: B256 = serde_json::from_value(request["params"][1].clone()).unwrap();
                json!({"jsonrpc":"2.0","id":request["id"],"result":word_at(slot)})
            })
            .collect()
    }

    const STORAGE_ACCOUNT: Address = Address::repeat_byte(0x5a);
    const STORAGE_HASH: B256 = B256::repeat_byte(0x77);

    fn storage_slots() -> [B256; 3] {
        [B256::with_last_byte(1), B256::with_last_byte(2), B256::repeat_byte(0xee)]
    }

    /// One batch, by block hash with the canonical flag; answers matched by id in any order.
    #[tokio::test]
    async fn storage_reads_are_one_batch_pinned_to_the_hash() {
        let (url, request) = answer_rpc(|batch| Value::Array(reversed_words(batch))).await;
        let slots = storage_slots();
        let words = over_http(&url).storage_at(STORAGE_ACCOUNT, &slots, STORAGE_HASH).await;
        assert_eq!(words, Ok(slots.map(|slot| U256::from_be_bytes(word_at(slot).0)).to_vec()));

        let batch = request.await.unwrap();
        let batch = batch.as_array().expect("one batch");
        assert_eq!(batch.len(), slots.len());
        for (request, slot) in batch.iter().zip(slots) {
            assert_eq!(request["method"], "eth_getStorageAt");
            assert_eq!(
                request["params"],
                json!([STORAGE_ACCOUNT, slot, {"blockHash": STORAGE_HASH, "requireCanonical": true}])
            );
        }

        let m = mocked();
        assert_eq!(m.engine.storage_at(STORAGE_ACCOUNT, &[], STORAGE_HASH).await, Ok(vec![]));
    }

    /// A batch answer not exactly one 32-byte word per request is a bad reply, not retried.
    #[tokio::test]
    async fn storage_replies_of_the_wrong_count_or_shape_are_bad_replies() {
        type Answer = fn(&Value) -> Value;
        let cases: [(&str, Answer); 7] = [
            ("a missing reply", |b| {
                let mut replies = reversed_words(b);
                replies.pop();
                Value::Array(replies)
            }),
            ("an extra reply", |b| {
                let mut replies = reversed_words(b);
                replies.push(json!({"jsonrpc":"2.0","id":99,"result":B256::ZERO}));
                Value::Array(replies)
            }),
            ("a repeated reply", |b| {
                let mut replies = reversed_words(b);
                replies[2] = replies[0].clone();
                Value::Array(replies)
            }),
            ("a foreign reply id", |b| {
                let mut replies = reversed_words(b);
                replies[1]["id"] = json!(99);
                Value::Array(replies)
            }),
            ("one reply for the batch", |b| reversed_words(b).remove(0)),
            ("a short word", |b| {
                let mut replies = reversed_words(b);
                replies[0]["result"] = json!("0x1");
                Value::Array(replies)
            }),
            ("a null word", |b| {
                let mut replies = reversed_words(b);
                replies[1]["result"] = Value::Null;
                Value::Array(replies)
            }),
        ];
        for (case, answer) in cases {
            let (url, _) = answer_rpc(answer).await;
            let err = over_http(&url)
                .storage_at(STORAGE_ACCOUNT, &storage_slots(), STORAGE_HASH)
                .await
                .unwrap_err();
            assert!(
                matches!(&err, EngineError::BadReply(msg) if msg.contains("eth_getStorageAt")),
                "{case}: {err:?}"
            );
            assert!(!err.is_retryable(), "{case}");
        }
    }

    /// Any EL error or transport failure is retryable, never a value.
    #[tokio::test]
    async fn storage_read_errors_are_retryable() {
        let m = mocked();
        m.l2.push_success(&B256::ZERO);
        m.l2.push(alloy_transport::mock::MockResponse::Failure(
            serde_json::from_value(json!({"code": -32001, "message": "block not found"})).unwrap(),
        ));
        m.l2.push_success(&B256::ZERO);
        let err =
            m.engine.storage_at(STORAGE_ACCOUNT, &storage_slots(), STORAGE_HASH).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::Transport(msg)
                if msg.contains("eth_getStorageAt") && msg.contains("-32001")),
            "{err:?}"
        );
        assert!(err.is_retryable());

        let (url, _) = answer_rpc(|_| {
            json!({"jsonrpc":"2.0","id":null,"error":{"code":-32010,"message":"batch too large"}})
        })
        .await;
        let html = http_200("text/html", "<html><body>Sign in</body></html>").await;
        let unreachable = mocked();
        for engine in [over_http(&url), over_http(&html), unreachable.engine] {
            let err = engine
                .storage_at(STORAGE_ACCOUNT, &storage_slots(), STORAGE_HASH)
                .await
                .unwrap_err();
            assert!(matches!(&err, EngineError::Transport(_)), "{err:?}");
            assert!(err.is_retryable(), "{err:?}");
        }
    }

    #[tokio::test]
    async fn capabilities_require_every_engine_method() {
        let m = mocked();
        m.auth.push_success(&REQUIRED_ENGINE_METHODS);
        assert_eq!(m.engine.check_capabilities().await, Ok(()));

        m.auth.push_success(&["engine_forkchoiceUpdatedV2", "engine_newPayloadV2"]);
        let err = m.engine.check_capabilities().await.unwrap_err();
        assert!(
            matches!(&err, EngineError::Setup(msg) if msg.contains("engine_getPayloadV6")),
            "{err:?}"
        );
    }

    #[tokio::test]
    async fn build_block_returns_the_hash_checked_golden_block() {
        let m = mocked();
        m.auth.push_success(&fcu(status("VALID", None), Some("0x0000000000000001")));
        m.auth.push_success(&golden_envelope());

        let parent = golden_v1().parent_hash;
        let block = m.engine.build_block(parent, attrs(golden_root())).await.expect("block");
        assert_eq!(block, golden_block());
        assert_eq!(block.header.hash_slow(), golden_v1().block_hash);
        assert_eq!(block.header.slot_number, Some(1));
        assert_eq!(
            block.header.block_access_list_hash,
            Some(alloy_primitives::keccak256(&golden_payload().block_access_list))
        );
    }

    /// A payload built for another root fails the hash check.
    #[tokio::test]
    async fn build_block_binds_the_attributes_root() {
        let m = mocked();
        m.auth.push_success(&fcu(status("VALID", None), Some("0x0000000000000001")));
        m.auth.push_success(&golden_envelope());

        let err = m.engine.build_block(B256::ZERO, attrs(B256::repeat_byte(0x77))).await;
        assert!(matches!(err, Err(EngineError::BlockHashMismatch { .. })), "{err:?}");
    }

    #[tokio::test]
    async fn build_block_requires_a_valid_status_and_a_payload_id() {
        for (reply, expected) in [
            (fcu(status("SYNCING", None), Some("0x0000000000000001")), PayloadVerdict::Syncing),
            (fcu(status("ACCEPTED", None), None), PayloadVerdict::Syncing),
            (
                fcu(status("INVALID", Some("bad parent")), None),
                PayloadVerdict::Invalid("bad parent".into()),
            ),
            (fcu(status("INVALID", None), None), PayloadVerdict::Invalid("INVALID".into())),
            (fcu(status("VALID", None), None), PayloadVerdict::Valid),
        ] {
            let m = mocked();
            m.auth.push_success(&reply);
            let err = m.engine.build_block(B256::ZERO, attrs(golden_root())).await;
            let err = err.expect_err("a build needs VALID plus a payload ID");
            assert_eq!(err, EngineError::BuildNotStarted(expected), "{reply}");
        }
    }

    #[tokio::test]
    async fn review_build_fcu_malformed_fields_remain_bad_replies() {
        for reply in [
            fcu(status("VALID", None), Some("malformed")),
            fcu(status("INVALID", None), Some("malformed")),
            json!({"payloadStatus": {"status":"INVALID", "latestValidHash":"malformed"}, "payloadId":null}),
        ] {
            let m = mocked();
            m.auth.push_success(&reply);
            let error = m.engine.build_block(B256::ZERO, attrs(golden_root())).await;
            assert!(matches!(error, Err(EngineError::BadReply(_))), "{reply}: {error:?}");
        }
    }

    #[tokio::test]
    async fn build_block_requires_a_parent_beacon_block_root() {
        let m = mocked();
        let mut attrs = attrs(golden_root());
        attrs.payload_attributes.parent_beacon_block_root = None;
        assert_eq!(
            m.engine.build_block(B256::ZERO, attrs).await,
            Err(EngineError::NotEtnaShaped("parent_beacon_block_root"))
        );
    }

    #[tokio::test]
    async fn new_payload_maps_the_status() {
        let cases = [
            (status("VALID", None), PayloadVerdict::Valid),
            (
                status("INVALID", Some("state root mismatch")),
                PayloadVerdict::Invalid("state root mismatch".into()),
            ),
            (status("INVALID", Some("")), PayloadVerdict::Invalid("INVALID".into())),
            (status("SYNCING", None), PayloadVerdict::Syncing),
            (status("ACCEPTED", None), PayloadVerdict::Syncing),
        ];
        for (reply, verdict) in cases {
            let m = mocked();
            push_rebuild(&m.auth);
            m.auth.push_success(&reply);
            assert_eq!(m.engine.new_payload(&golden_block()).await, Ok(verdict), "{reply}");
        }
    }

    /// `INVALID_BLOCK_HASH` is not a V3+ status: a reply with it, or no result, is a reply error.
    #[tokio::test]
    async fn new_payload_rejects_an_unknown_status() {
        for reply in [status("INVALID_BLOCK_HASH", Some("bad hash")), Value::Null, json!({})] {
            let m = mocked();
            push_rebuild(&m.auth);
            m.auth.push_success(&reply);
            let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
            assert!(
                matches!(&err, EngineError::BadReply(msg)
                    if msg.contains(AUTH) && msg.contains("engine_newPayloadV5")),
                "{reply}: {err:?}"
            );
            assert!(!err.is_retryable(), "{reply}");
        }
    }

    /// `INVALID` with a `null` or absent `validationError` is still a verdict, not a retried error.
    #[tokio::test]
    async fn invalid_without_a_validation_error_is_invalid() {
        let null = json!({ "status": "INVALID", "latestValidHash": null, "validationError": null });
        let absent = json!({ "status": "INVALID", "latestValidHash": B256::repeat_byte(1) });
        for reply in [null, absent] {
            let m = mocked();
            push_rebuild(&m.auth);
            m.auth.push_success(&reply);
            assert_eq!(
                m.engine.new_payload(&golden_block()).await,
                Ok(PayloadVerdict::Invalid("INVALID".into())),
                "newPayload {reply}"
            );

            let m = mocked();
            m.auth.push_success(&fcu(reply.clone(), None));
            let head = B256::repeat_byte(0x0a);
            assert_eq!(
                m.engine.forkchoice(head, head, B256::ZERO).await,
                Ok(PayloadVerdict::Invalid("INVALID".into())),
                "forkchoice {reply}"
            );
        }
    }

    /// Only the missing diagnostic is repaired: a malformed `latestValidHash` is still a bad reply.
    #[tokio::test]
    async fn malformed_status_fields_are_bad_replies() {
        let malformed = |status: &str| json!({ "status": status, "latestValidHash": "malformed", "validationError": null });
        for reply in [malformed("VALID"), malformed("INVALID"), malformed("SYNCING")] {
            let m = mocked();
            push_rebuild(&m.auth);
            m.auth.push_success(&reply);
            let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
            assert!(
                matches!(&err, EngineError::BadReply(msg) if msg.contains("engine_newPayloadV5")),
                "newPayload {reply}: {err:?}"
            );
            assert!(!err.is_retryable(), "newPayload {reply}");

            let m = mocked();
            m.auth.push_success(&fcu(reply.clone(), None));
            let head = B256::repeat_byte(0x0a);
            let err = m.engine.forkchoice(head, head, B256::ZERO).await.unwrap_err();
            assert!(
                matches!(&err, EngineError::BadReply(msg)
                    if msg.contains("engine_forkchoiceUpdatedV4")),
                "forkchoice {reply}: {err:?}"
            );
            assert!(!err.is_retryable(), "forkchoice {reply}");
        }
    }

    /// A JSON-RPC error object keeps its code and message.
    #[tokio::test]
    async fn json_rpc_error_replies_are_reply_errors() {
        let error = |code: i64, message: &str| -> alloy_transport::mock::MockResponse {
            alloy_transport::mock::MockResponse::Failure(
                serde_json::from_value(json!({ "code": code, "message": message })).unwrap(),
            )
        };
        let m = mocked();
        m.auth.push(error(-38002, "Invalid forkchoice state"));
        let err = m.engine.forkchoice(B256::ZERO, B256::ZERO, B256::ZERO).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::ErrorReply { call, code: -38002, message }
                if call.contains(AUTH) && call.contains("engine_forkchoiceUpdatedV4")
                    && message == "Invalid forkchoice state"),
            "{err:?}"
        );
        assert!(!err.is_retryable(), "invalid forkchoice state is a verdict");

        m.auth.push(error(-32602, "Invalid params"));
        let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::ErrorReply { call, code: -32602, .. }
                if call.contains("engine_forkchoiceUpdatedV4")),
            "{err:?}"
        );
        assert!(!err.is_retryable(), "invalid params is a verdict");

        m.auth.push_success(&fcu(status("VALID", None), Some("0x0000000000000001")));
        m.auth.push(error(-38001, "Unknown payload"));
        let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::ErrorReply { call, code: -38001, .. }
                if call.contains("engine_getPayloadV6")),
            "{err:?}"
        );
        assert!(!err.is_retryable(), "an unknown payload is a verdict");

        m.auth.push_success(&fcu(status("VALID", None), Some("0x0000000000000001")));
        m.auth.push(error(-32603, "block access list exceeds the item limit"));
        let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::RebuildRefused(reply)
                if matches!(&**reply, EngineError::ErrorReply { call, code: -32603, .. }
                    if call.contains("engine_getPayloadV6"))),
            "{err:?}"
        );
        assert!(err.is_retryable(), "a refused rebuild may be transient");

        push_rebuild(&m.auth);
        m.auth.push(error(-32603, "beacon consensus engine task stopped"));
        let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::ErrorReply { call, code: -32603, .. }
                if call.contains("engine_newPayloadV5")),
            "{err:?}"
        );
        assert!(err.is_retryable(), "an internal error is transient");

        m.l2.push(error(-32000, "header not found"));
        let err = m.engine.header_by_number(1).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::ErrorReply { call, code: -32000, .. }
                if call.contains(L2) && call.contains("eth_getBlockByNumber")),
            "{err:?}"
        );
        assert!(err.is_retryable(), "a server-range error is transient");
    }

    /// Serves every HTTP request with `200 OK`, `content_type` and `body`, like a proxy page.
    async fn http_200(content_type: &'static str, body: &'static str) -> Url {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
        tokio::spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                tokio::spawn(async move {
                    // Read the whole request (head and `content-length` body) before answering.
                    let (mut request, mut chunk) = (Vec::new(), [0u8; 4096]);
                    loop {
                        if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                            let head = String::from_utf8_lossy(&request[..end]).to_lowercase();
                            let len = head
                                .lines()
                                .find_map(|line| line.strip_prefix("content-length:"))
                                .and_then(|len| len.trim().parse::<usize>().ok())
                                .unwrap_or(0);
                            if request.len() >= end + 4 + len {
                                break;
                            }
                        }
                        match socket.read(&mut chunk).await {
                            Ok(0) | Err(_) => return,
                            Ok(n) => request.extend_from_slice(&chunk[..n]),
                        }
                    }
                    let response = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\n\
                         connection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(response.as_bytes()).await;
                    let _ = socket.shutdown().await;
                });
            }
        });
        url
    }

    /// An [`RpcEngine`] whose public and Engine API endpoints are both `url`, over HTTP.
    fn over_http(url: &Url) -> RpcEngine {
        RpcEngine::from_parts(
            ProviderBuilder::default().connect_http(url.clone()),
            url.to_string(),
            ProviderBuilder::default().connect_http(url.clone()),
            url.to_string(),
        )
    }

    /// A 200 whose body is not JSON (a proxy page) is a retried transport failure; JSON that does
    /// not decode stays [`EngineError::BadReply`].
    #[tokio::test]
    async fn a_non_json_body_is_a_transport_error() {
        let engine = over_http(&http_200("text/html", "<html><body>Sign in</body></html>").await);
        let errors = [
            engine.new_payload(&golden_block()).await.unwrap_err(),
            engine.forkchoice(B256::ZERO, B256::ZERO, B256::ZERO).await.unwrap_err(),
            engine.header_by_number(1).await.unwrap_err(),
        ];
        for (err, method) in errors.iter().zip([
            "engine_forkchoiceUpdatedV4",
            "engine_forkchoiceUpdatedV4",
            "eth_getBlockByNumber",
        ]) {
            assert!(
                matches!(err, EngineError::Transport(msg) if msg.contains(method) && msg.contains("Sign in")),
                "{err:?}"
            );
            assert!(err.is_retryable());
        }

        let engine = over_http(&http_200("application/json", r#"{"login":"required"}"#).await);
        let errors = [
            engine.new_payload(&golden_block()).await.unwrap_err(),
            engine.forkchoice(B256::ZERO, B256::ZERO, B256::ZERO).await.unwrap_err(),
            engine.header_by_number(1).await.unwrap_err(),
        ];
        for err in errors {
            assert!(matches!(&err, EngineError::BadReply(_)), "{err:?}");
            assert!(!err.is_retryable());
        }
    }

    /// A reply that fails to decode is classified by whether it is JSON at all.
    #[test]
    fn undecodable_replies_are_classified_by_whether_they_are_json() {
        let deser = |text: &str| {
            TransportError::deser_err(serde_json::from_str::<Value>("x").unwrap_err(), text)
        };
        for text in ["<html>502 Bad Gateway</html>", "", "Bad Gateway", "{\"status\":"] {
            let err = transport_error("engine_x at http://el.test/".into(), deser(text));
            assert!(matches!(&err, EngineError::Transport(_)), "{text:?}: {err:?}");
        }
        for text in ["null", "{}", "[]", r#"{"status":"MAYBE"}"#, "  \"text\"\n"] {
            let err = transport_error("engine_x at http://el.test/".into(), deser(text));
            assert!(matches!(&err, EngineError::BadReply(_)), "{text:?}: {err:?}");
        }
    }

    #[tokio::test]
    async fn new_payload_rejects_a_non_etna_block_before_sending() {
        let m = mocked();
        let mut block = golden_block();
        block.header.parent_beacon_block_root = None;
        assert_eq!(
            m.engine.new_payload(&block).await,
            Err(EngineError::NotEtnaShaped("parent_beacon_block_root"))
        );
    }

    #[tokio::test]
    async fn forkchoice_maps_the_status() {
        let cases = [
            (status("VALID", None), PayloadVerdict::Valid),
            (
                status("INVALID", Some("unknown ancestor")),
                PayloadVerdict::Invalid("unknown ancestor".into()),
            ),
            (status("SYNCING", None), PayloadVerdict::Syncing),
        ];
        for (reply, verdict) in cases {
            let m = mocked();
            m.auth.push_success(&fcu(reply.clone(), None));
            let head = B256::repeat_byte(0x0a);
            assert_eq!(m.engine.forkchoice(head, head, B256::ZERO).await, Ok(verdict), "{reply}");
        }
    }

    #[tokio::test]
    async fn header_by_number_returns_the_hash_checked_header() {
        let block: Value = serde_json::from_str::<Value>(ANVIL).unwrap()["block"].clone();
        let hash: B256 = serde_json::from_value(block["hash"].clone()).unwrap();

        let m = mocked();
        m.l2.push_success(&block);
        let header = m.engine.header_by_number(1).await.expect("header").expect("present");
        assert_eq!(header.hash_slow(), hash);

        m.l2.push_success(&Value::Null);
        m.l2.push_success(&Value::Null);
        assert_eq!(m.engine.header_by_number(2).await, Ok(None));

        let mut tampered = block;
        tampered["gasUsed"] = Value::String("0x5".into());
        m.l2.push_success(&tampered);
        let err = m.engine.header_by_number(1).await;
        assert!(
            matches!(err, Err(EngineError::HeaderHashMismatch { number: 1, reported, .. }) if reported == hash),
            "{err:?}"
        );
    }

    #[tokio::test]
    async fn imported_header_without_a_body_is_read_from_the_els_raw_header_index() {
        let block = golden_block();
        let m = mocked();
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&alloy_primitives::Bytes::from(alloy_rlp::encode(&block.header)));
        assert_eq!(
            m.engine.header_by_number(block.header.number).await.unwrap(),
            Some(block.header)
        );
    }

    #[tokio::test]
    async fn imported_finalized_header_does_not_require_its_pruned_body() {
        let block = golden_block();
        let m = mocked();
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&alloy_primitives::Bytes::from(alloy_rlp::encode(&block.header)));
        assert_eq!(m.engine.finalized_header().await.unwrap(), Some(block.header));
    }

    #[tokio::test]
    async fn imported_parent_state_still_needs_a_real_state_probe_after_raw_header_lookup() {
        let block = golden_block();
        let hash = block.header.hash_slow();
        let m = mocked();
        m.l2.push_failure(
            serde_json::from_value(json!({"code":4444,"message":"pruned history unavailable"}))
                .unwrap(),
        );
        m.l2.push_success(&alloy_primitives::Bytes::from(alloy_rlp::encode(&block.header)));
        m.l2.push_success(&"0x0");
        assert!(m.engine.historical_state_available(hash).await.unwrap());
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&alloy_primitives::Bytes::from(alloy_rlp::encode(&block.header)));
        m.l2.push_failure_msg("parent state unavailable");
        assert!(m.engine.historical_state_available(hash).await.is_err());
    }

    #[tokio::test]
    async fn imported_raw_headers_reject_wrong_identity_and_trailing_rlp() {
        let block = golden_block();
        let m = mocked();
        let mut wrong_number = block.header.clone();
        wrong_number.number += 1;
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&Bytes::from(alloy_rlp::encode(&wrong_number)));
        assert!(matches!(
            m.engine.header_by_number(block.header.number).await,
            Err(EngineError::HeaderNumberMismatch { .. })
        ));

        let m = mocked();
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&Bytes::from(alloy_rlp::encode(&block.header)));
        assert!(matches!(
            m.engine.historical_state_available(B256::ZERO).await,
            Err(EngineError::BlockHashMismatch { .. })
        ));

        for bytes in [
            vec![0xc0],
            {
                let mut trailing = alloy_rlp::encode(&block.header);
                trailing.push(0);
                trailing
            },
            vec![0; MAX_RAW_HEADER_BYTES + 1],
        ] {
            let m = mocked();
            m.l2.push_success(&Value::Null);
            m.l2.push_success(&Bytes::from(bytes));
            assert!(matches!(
                m.engine.header_by_number(block.header.number).await,
                Err(EngineError::BadReply(_))
            ));
        }
    }

    #[tokio::test]
    async fn imported_raw_header_absence_remains_unavailable_and_other_errors_do_not_fallback() {
        for code in [-32001, -32601, -32004] {
            let m = mocked();
            m.l2.push_success(&Value::Null);
            m.l2.push_failure(
                serde_json::from_value(json!({"code":code,"message":"not available"})).unwrap(),
            );
            assert_eq!(m.engine.header_by_number(1).await.unwrap(), None);
        }
        let block = golden_block();
        let m = mocked();
        m.l2.push_failure(
            serde_json::from_value(json!({"code":-32603,"message":"ordinary own EL failure"}))
                .unwrap(),
        );
        m.l2.push_success(&Bytes::from(alloy_rlp::encode(&block.header)));
        assert!(matches!(
            m.engine.header_by_number(block.header.number).await,
            Err(EngineError::ErrorReply { code: -32603, .. })
        ));
    }

    #[tokio::test]
    async fn recovery_reads_finalized_and_historical_state_without_engine_writes() {
        let block: Value = serde_json::from_str::<Value>(ANVIL).unwrap()["block"].clone();
        let hash: B256 = serde_json::from_value(block["hash"].clone()).unwrap();
        let m = mocked();
        m.l2.push_success(&block);
        assert_eq!(m.engine.finalized_header().await.unwrap().unwrap().hash_slow(), hash);
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&Value::Null);
        assert_eq!(m.engine.finalized_header().await.unwrap(), None);
        m.l2.push_success(&block);
        m.l2.push_success(&"0x0");
        assert!(m.engine.historical_state_available(hash).await.unwrap());
        m.l2.push_success(&Value::Null);
        m.l2.push_success(&Value::Null);
        assert!(!m.engine.historical_state_available(hash).await.unwrap());
        m.l2.push_success(&block);
        m.l2.push_failure_msg("private provider credential");
        assert!(m.engine.historical_state_available(hash).await.is_err());
        m.l2.push_success(&json!({"malformed":"credential-bearing upstream payload"}));
        assert!(matches!(m.engine.finalized_header().await, Err(EngineError::BadReply(_))));
        let mut bad = block;
        bad["gasUsed"] = json!("0x5");
        m.l2.push_success(&bad);
        assert!(matches!(
            m.engine.finalized_header().await,
            Err(EngineError::HeaderHashMismatch { .. })
        ));
    }

    /// An answer for another block than requested is refused, even though it is self-consistent.
    #[tokio::test]
    async fn header_by_number_rejects_another_block() {
        let block: Value = serde_json::from_str::<Value>(ANVIL).unwrap()["block"].clone();
        let m = mocked();
        m.l2.push_success(&block);
        let err = m.engine.header_by_number(2).await;
        assert_eq!(err, Err(EngineError::HeaderNumberMismatch { requested: 2, got: 1 }));
        assert!(!err.unwrap_err().is_retryable());
    }

    /// An empty mock queue fails in transport, naming the endpoint and method.
    #[tokio::test]
    async fn transport_errors_name_the_endpoint_and_method() {
        let m = mocked();
        let err = m.engine.forkchoice(B256::ZERO, B256::ZERO, B256::ZERO).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::Transport(msg)
                if msg.contains(AUTH) && msg.contains("engine_forkchoiceUpdatedV4")),
            "{err:?}"
        );
        assert!(err.is_retryable());

        let err = m.engine.new_payload(&golden_block()).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::Transport(msg)
                if msg.contains("engine_forkchoiceUpdatedV4")),
            "{err:?}"
        );

        let err = m.engine.header_by_number(1).await.unwrap_err();
        assert!(
            matches!(&err, EngineError::Transport(msg)
                if msg.contains(L2) && msg.contains("eth_getBlockByNumber")),
            "{err:?}"
        );
    }

    /// An `https` Engine API endpoint is refused at startup: the JWT client speaks plain HTTP.
    #[test]
    fn new_validates_schemes_and_the_jwt_secret() {
        let jwt = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/docker/jwt.hex"));
        let http = |s: &str| Url::parse(s).unwrap();
        let new = |l2: &str, auth: &str, jwt: &Path| {
            RpcEngine::new(http(l2), http(auth), jwt, Duration::from_secs(5))
        };

        assert!(new(L2, AUTH, jwt).is_ok());
        assert!(new("https://l2.test/", AUTH, jwt).is_ok());
        for (l2, auth, flag) in [
            ("ws://l2.test", AUTH, "l2.http"),
            (L2, "ipc://auth.test", "l2.auth"),
            (L2, "https://auth.test", "l2.auth"),
        ] {
            let err = new(l2, auth, jwt).unwrap_err();
            assert!(
                matches!(&err, EngineError::Setup(msg) if msg.starts_with(flag) && msg.contains("scheme")),
                "{l2} {auth}: {err:?}"
            );
        }
        let err = new(L2, "https://auth.test", jwt).unwrap_err().to_string();
        assert!(err.contains("plain HTTP only"), "{err}");
        let err = new(L2, AUTH, Path::new("/nonexistent/jwt.hex")).unwrap_err();
        assert!(
            matches!(&err, EngineError::Setup(msg) if msg.contains("/nonexistent/jwt.hex")),
            "{err:?}"
        );
    }

    #[test]
    fn engine_setup_and_debug_hide_endpoint_credentials() {
        let jwt = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/docker/jwt.hex"));
        let endpoint = |scheme| {
            Url::parse(&format!(
                "{scheme}://user-secret:pass-secret@localhost/path-secret?key=query-secret"
            ))
            .unwrap()
        };
        let error =
            RpcEngine::new(endpoint("http"), endpoint("https"), jwt, Duration::from_secs(1))
                .unwrap_err();
        let engine =
            RpcEngine::new(endpoint("http"), endpoint("http"), jwt, Duration::from_secs(1))
                .unwrap();
        let call_error = engine
            .auth_error("engine_getPayloadV6", RpcClientError::RpcMessage("unreachable".into()));
        let rendered = format!("{error}\n{error:?}\n{engine:?}\n{call_error}\n{call_error:?}");
        for credential in ["user-secret", "pass-secret", "path-secret", "query-secret"] {
            assert!(!rendered.contains(credential), "Engine errors or debug exposed {credential}");
        }
        assert!(error.to_string().contains("l2.auth"));
        assert!(call_error.to_string().contains("engine_getPayloadV6"));
    }
}
