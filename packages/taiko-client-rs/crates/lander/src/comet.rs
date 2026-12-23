//! Decided blocks from the operator's own CometBFT node, over JSON-RPC.

use std::time::Duration;

use abci::{ExecutionBlock, envelope::single_envelope};
use alloy_primitives::{B256, Bytes};
use async_trait::async_trait;
use base64::{Engine, prelude::BASE64_STANDARD};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use url::Url;

use crate::error::{LanderError, Result};

/// Node identity and latest locally decided block height.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CometStatus {
    /// The generation-qualified Etna CometBFT chain id.
    pub chain_id: String,
    /// Latest decided height reported by the node.
    pub height: u64,
}

/// What a landing needs of one decided block.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DecidedBlock {
    /// The CometBFT block hash.
    pub comet_hash: B256,
    /// The execution block it decided.
    pub execution: ExecutionBlock,
}

/// Read-only source of decided blocks.
#[async_trait]
pub trait CometSource: Send + Sync {
    /// Reads chain identity and available decided progress.
    async fn status(&self) -> Result<CometStatus>;
    /// Reads the decided block at `height`.
    async fn block(&self, height: u64) -> Result<DecidedBlock>;
}

/// HTTP JSON-RPC source.
#[derive(Clone, Debug)]
pub struct HttpCometSource {
    /// Endpoint; may hold credentials, so errors never include it.
    url: Url,
    /// Client whose timeout covers the whole request, body included.
    client: reqwest::Client,
}

/// JSON-RPC envelope.
#[derive(Deserialize)]
struct RpcResponse<T> {
    /// Result payload, absent on JSON-RPC errors.
    result: Option<T>,
    /// Remote JSON-RPC failure.
    error: Option<RpcError>,
}

/// JSON-RPC error; only the code is read, as messages may echo credentials.
#[derive(Deserialize)]
struct RpcError {
    /// Numeric protocol error code.
    code: i64,
}

/// Fields used from `/status`.
#[derive(Deserialize)]
struct StatusResponse {
    /// Node info.
    node_info: NodeInfo,
    /// Sync info.
    sync_info: SyncInfo,
}

/// Fields used from `node_info`.
#[derive(Deserialize)]
struct NodeInfo {
    /// Chain ID.
    network: String,
}

/// Fields used from `sync_info`.
#[derive(Deserialize)]
struct SyncInfo {
    /// Decimal string.
    latest_block_height: String,
}

/// Fields used from `/block`.
#[derive(Deserialize)]
struct BlockResponse {
    /// Block ID.
    block_id: BlockId,
    /// The block.
    block: Block,
}

/// Fields used from `block_id`.
#[derive(Deserialize)]
struct BlockId {
    /// CometBFT block hash.
    hash: B256,
}

/// Fields used from `block`.
#[derive(Deserialize)]
struct Block {
    /// Block data.
    data: BlockData,
}

/// Fields used from `block.data`.
#[derive(Deserialize)]
struct BlockData {
    /// Base64 transactions; an Etna block has one, its envelope.
    txs: Vec<String>,
}

impl HttpCometSource {
    /// An HTTP(S) source with one deadline per request.
    pub fn new(url: Url, timeout: Duration) -> Result<Self> {
        let client = reqwest::Client::builder()
            .timeout(timeout)
            .build()
            .map_err(|e| LanderError::Configuration(format!("Comet HTTP client: {e}")))?;
        Ok(Self { url, client })
    }

    /// Sends one RPC. Errors never quote the URL or the reply, which may hold credentials.
    async fn rpc<T: DeserializeOwned>(&self, method: &str, params: Value) -> Result<T> {
        let transport =
            |e: reqwest::Error| temporary(method, format!("transport: {}", e.without_url()));
        let response = self
            .client
            .post(self.url.clone())
            .json(&json!({"jsonrpc":"2.0","id":1,"method":method,"params":&params}))
            .send()
            .await
            .map_err(transport)?;
        if !response.status().is_success() {
            return Err(temporary(method, format!("HTTP status {}", response.status())));
        }
        let body = response.bytes().await.map_err(transport)?;
        let reply: RpcResponse<T> = serde_json::from_slice(&body).map_err(|e| {
            temporary(method, format!("malformed reply at line {} column {}", e.line(), e.column()))
        })?;
        match reply {
            RpcResponse { result: Some(result), error: None } => Ok(result),
            RpcResponse { error: Some(error), .. } if method == "block" => {
                Err(LanderError::Unavailable(format!(
                    "Comet block {}: JSON-RPC code {}",
                    params["height"], error.code
                )))
            }
            RpcResponse { error, .. } => Err(temporary(
                method,
                format!("no result, JSON-RPC code {:?}", error.map(|error| error.code)),
            )),
        }
    }
}

/// A retryable failure of the Comet RPC `method`.
fn temporary(method: &str, reason: String) -> LanderError {
    LanderError::Temporary(format!("Comet {method}: {reason}"))
}

#[async_trait]
impl CometSource for HttpCometSource {
    async fn status(&self) -> Result<CometStatus> {
        let response: StatusResponse = self.rpc("status", json!({})).await?;
        let height = response
            .sync_info
            .latest_block_height
            .parse()
            .map_err(|e| temporary("status", format!("height: {e}")))?;
        Ok(CometStatus { chain_id: response.node_info.network, height })
    }

    async fn block(&self, height: u64) -> Result<DecidedBlock> {
        let response: BlockResponse =
            self.rpc("block", json!({"height":height.to_string()})).await?;
        let txs = response
            .block
            .data
            .txs
            .iter()
            .map(|tx| BASE64_STANDARD.decode(tx).map(Bytes::from))
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(|e| temporary("block", format!("transaction at height {height}: {e}")))?;
        let envelope = single_envelope(&txs)
            .map_err(|e| LanderError::Safety(format!("Comet block {height}: {e}")))?;
        Ok(DecidedBlock { comet_hash: response.block_id.hash, execution: envelope.block })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{chain, http::serve};

    async fn source(reply: Value) -> HttpCometSource {
        let (url, _) = serve(move |_| (200, reply.clone())).await;
        HttpCometSource::new(url, Duration::from_secs(5)).unwrap()
    }

    fn result(value: Value) -> Value {
        json!({"jsonrpc":"2.0","id":1,"result":value})
    }

    #[tokio::test]
    async fn rpc_errors_do_not_echo_credentials_from_upstream_replies() {
        let endpoint = "https://user-secret:pass-secret@provider/path-secret?key=query-secret";
        for reply in [
            json!({"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":endpoint,"data":endpoint}}),
            result(json!(endpoint)),
            json!("<html>gateway unavailable</html>"),
        ] {
            let error = source(reply).await.status().await.unwrap_err();
            assert!(matches!(error, LanderError::Temporary(_)), "{error}");
            assert!(!error.to_string().contains("secret"), "{error}");
        }
    }

    #[tokio::test]
    async fn reads_the_decided_height_and_block() {
        let status = json!({"node_info":{"network":"etna-x"},
            "sync_info":{"latest_block_height":"27"}});
        assert_eq!(
            source(result(status)).await.status().await.unwrap(),
            CometStatus { chain_id: "etna-x".into(), height: 27 }
        );
        let decided = chain::decided(7, B256::repeat_byte(1), 10);
        let envelope = abci::EtnaEnvelope { block: decided.execution.clone(), anchor: None };
        let tx = BASE64_STANDARD.encode(envelope.encode());
        let hash = alloy_primitives::hex::encode_upper(decided.comet_hash);
        let block = |txs: Value| {
            result(json!({"block_id":{"hash":hash},"block":{"header":{},"data":{"txs":txs}}}))
        };
        assert_eq!(source(block(json!([tx]))).await.block(7).await.unwrap(), decided);
        for txs in [json!([]), json!([tx, tx]), json!(["AAAA"])] {
            let error = source(block(txs)).await.block(7).await.unwrap_err();
            assert!(matches!(error, LanderError::Safety(_)), "{error}");
        }
    }

    #[tokio::test]
    async fn a_pruned_block_names_its_height() {
        let pruned = json!({"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"pruned"}});
        let error = source(pruned).await.block(7).await.unwrap_err();
        assert!(matches!(&error, LanderError::Unavailable(m) if m.contains("\"7\"")), "{error}");
    }
}
