//! The Inbox and the L1 reference block, read from the operator's own L1 node.

use abci::{
    ChainParams,
    l1::{
        layout::inbox::LandingRecord,
        source::{L1Error, L1Source, RpcL1Source},
    },
};
use alloy::contract::Error as ContractError;
use alloy_eips::BlockId;
use alloy_primitives::{Address, B256, U256};
use alloy_provider::{Provider, RootProvider};
use alloy_rpc_types::TransactionRequest;
use async_trait::async_trait;

use crate::{
    contracts::IEtnaInbox::{self, IEtnaInboxInstance},
    error::{LanderError, Result, sanitized_rpc_error},
    types::LandingSnapshot,
};

/// EIP-2935's block-hash retention window, as enforced by the pinned Inbox.
const REFERENCE_WINDOW: u64 = 8191;
/// EIP-2935 system contract, matching the Inbox's pinned reference-hash resolver.
const HISTORY_STORAGE_ADDRESS: Address =
    alloy_primitives::address!("0000f90827f1c53a10cb7a02335b175320002935");
/// Within this many blocks the Inbox uses BLOCKHASH rather than the history contract.
const BLOCKHASH_WINDOW: u64 = 256;

/// The operator's own view of L1.
#[async_trait]
pub trait LandingSource: Send + Sync {
    /// Reads the checkpoint and the Inbox settings at one canonical L1 block hash.
    async fn snapshot(&self) -> Result<LandingSnapshot>;
    /// Reads `height`'s landing record at the snapshot's block; all zero when nothing landed.
    async fn landing(&self, snapshot: &LandingSnapshot, height: u64) -> Result<LandingRecord>;
    /// The finalized L1 block number.
    async fn finalized_number(&self) -> Result<u64>;
    /// The canonical L1 hash at `number`.
    async fn canonical_hash(&self, number: u64) -> Result<B256>;
    /// Refuses, as [`LanderError::Stale`], a reference that is not canonical or whose hash the
    /// Inbox cannot read.
    async fn validate_reference(
        &self,
        snapshot: &LandingSnapshot,
        number: u64,
        hash: B256,
    ) -> Result<()>;
}

/// Public RPC adapter; all mutable Inbox reads use EIP-1898's canonical hash selector.
#[derive(Clone, Debug)]
pub struct RpcLandingSource {
    /// L1 public provider.
    provider: RootProvider,
    /// Block number and hash reads over the same provider.
    blocks: RpcL1Source,
    /// The configured chain ids, Inbox and configuration hash.
    params: ChainParams,
}

impl RpcLandingSource {
    /// Wraps a provider whose HTTP deadline and chain id the caller has set and checked.
    pub fn new(provider: RootProvider, params: ChainParams) -> Self {
        Self { blocks: RpcL1Source::new(provider.clone()), provider, params }
    }

    /// The Inbox's views.
    fn inbox(&self) -> IEtnaInboxInstance<&RootProvider> {
        IEtnaInbox::new(self.params.inbox, &self.provider)
    }
}

#[async_trait]
impl LandingSource for RpcLandingSource {
    async fn snapshot(&self) -> Result<LandingSnapshot> {
        let l1_block_number = self
            .provider
            .get_block_number()
            .await
            .map_err(|e| sanitized_rpc_error("L1 head", e))?;
        let l1_block_hash = self.canonical_hash(l1_block_number).await?;
        let at = BlockId::hash_canonical(l1_block_hash);
        let inbox = self.inbox();
        let config_hash = inbox.configHash().block(at).call().await.map_err(view_error)?;
        if config_hash != self.params.config_hash() {
            return Err(LanderError::Configuration(
                "Inbox configuration hash differs from the built-in chain id, staking proxy and U"
                    .into(),
            ));
        }
        let checkpoint = inbox.lastCheckpoint().block(at).call().await.map_err(view_error)?;
        if checkpoint.blockHash.is_zero() {
            return Err(LanderError::Configuration("the Inbox has no Etna start".into()));
        }
        let landing = inbox
            .landings(U256::from(checkpoint.height))
            .block(at)
            .call()
            .await
            .map_err(view_error)?;
        let generation = inbox.recoveryGeneration().block(at).call().await.map_err(view_error)?;
        let max_batch_blocks = inbox.maxBatchBlocks().block(at).call().await.map_err(view_error)?;
        Ok(LandingSnapshot {
            l1_block_hash,
            l1_block_number,
            l1_chain_id: self.params.l1_chain_id,
            l2_chain_id: self.params.l2_chain_id,
            inbox: self.params.inbox,
            generation: generation.to(),
            checkpoint_height: checkpoint.height.to(),
            checkpoint_hash: checkpoint.blockHash,
            checkpoint_comet_hash: landing.cometHash,
            config_hash,
            max_batch_blocks,
        })
    }

    async fn landing(&self, snapshot: &LandingSnapshot, height: u64) -> Result<LandingRecord> {
        let record = self
            .inbox()
            .landings(U256::from(height))
            .block(BlockId::hash_canonical(snapshot.l1_block_hash))
            .call()
            .await
            .map_err(view_error)?;
        Ok(LandingRecord {
            parent_height: record.parentHeight.to(),
            generation: record.generation.to(),
            el_hash: record.elHash,
            comet_hash: record.cometHash,
        })
    }

    async fn finalized_number(&self) -> Result<u64> {
        self.blocks.finalized_number().await.map_err(block_error)
    }

    async fn canonical_hash(&self, number: u64) -> Result<B256> {
        self.blocks.canonical_hash(number).await.map_err(block_error)
    }

    async fn validate_reference(
        &self,
        snapshot: &LandingSnapshot,
        number: u64,
        hash: B256,
    ) -> Result<()> {
        if number >= snapshot.l1_block_number ||
            snapshot.l1_block_number - number > REFERENCE_WINDOW
        {
            return Err(LanderError::Stale(format!(
                "L1 reference {number} is unavailable at L1 {}",
                snapshot.l1_block_number
            )));
        }
        if self.canonical_hash(number).await? != hash {
            return Err(LanderError::Stale(format!("L1 reference {number} is no longer canonical")));
        }
        if snapshot.l1_block_number - number > BLOCKHASH_WINDOW {
            let call = TransactionRequest::default()
                .to(HISTORY_STORAGE_ADDRESS)
                .input(U256::from(number).to_be_bytes::<32>().to_vec().into());
            let served = self
                .provider
                .call(call)
                .block(BlockId::hash_canonical(snapshot.l1_block_hash))
                .await
                .map_err(|e| sanitized_rpc_error("EIP-2935 history", e))?;
            if served.as_ref() != hash.as_slice() {
                return Err(LanderError::Stale(format!(
                    "EIP-2935 history does not serve L1 reference {number} at snapshot {}",
                    snapshot.l1_block_number
                )));
            }
        }
        Ok(())
    }
}

/// Whether a landing of the snapshot's generation ended at `height` on its settled history: the
/// checkpoint or an ancestor through the records' parent links, as export requires
/// (DATA-5.3-4). A rollback can strand an old record off that chain, so a record alone does not
/// count.
pub(crate) async fn landed(
    l1: &dyn LandingSource,
    snapshot: &LandingSnapshot,
    height: u64,
) -> Result<bool> {
    let mut at = snapshot.checkpoint_height;
    while at >= height {
        let record = l1.landing(snapshot, at).await?;
        // The generation's start: the start write, or a checkpoint an older generation landed.
        if record.comet_hash.is_zero() || record.generation != snapshot.generation {
            return Ok(false);
        }
        if at == height {
            return Ok(true);
        }
        at = record.parent_height;
    }
    Ok(false)
}

/// An Inbox view failure: a transport error is retried, an address without the Inbox's ABI is not.
fn view_error(error: ContractError) -> LanderError {
    match error {
        ContractError::TransportError(error) => sanitized_rpc_error("Inbox view", error),
        _ => {
            LanderError::Configuration("the configured address does not answer as an Inbox".into())
        }
    }
}

/// A failed L1 block read; RPC errors are not rendered, as they can hold endpoint credentials.
fn block_error(error: L1Error) -> LanderError {
    match error {
        L1Error::Rpc(_) => LanderError::Temporary("L1 RPC failure".into()),
        error => LanderError::Temporary(error.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use abci::ChainParamsExt;
    use alloy::sol_types::{SolCall, SolValue};
    use alloy_primitives::Bytes;
    use serde_json::{Value, json};

    use super::*;
    use crate::{
        contracts::IEtnaInbox::{
            configHashCall, landingsCall, lastCheckpointCall, maxBatchBlocksCall,
            recoveryGenerationCall,
        },
        test_utils::http::{Request, serve},
    };

    const HEAD: u64 = 300;

    fn l1_hash(number: u64) -> B256 {
        B256::from(U256::from(number))
    }

    fn params() -> ChainParams {
        let mut params = ChainParams::builtin(167_001).unwrap();
        // The statement's chain id is a full uint256.
        params.l1_chain_id = U256::MAX;
        params.inbox = Address::repeat_byte(0x11);
        params
    }

    /// An L1 at [`HEAD`] with block 280 finalized, whose calls `call(to, input)` answers. Every
    /// call must be pinned to the head's canonical hash.
    async fn l1(
        call: impl Fn(Address, &[u8]) -> Vec<u8> + Send + Sync + 'static,
    ) -> (RpcLandingSource, Arc<Mutex<Vec<Request>>>) {
        let (url, seen) = serve(move |request| {
            let request = request.json();
            let params = &request["params"];
            let result = match request["method"].as_str().unwrap() {
                "eth_blockNumber" => json!(U256::from(HEAD)),
                "eth_getBlockByNumber" => {
                    let number = match params[0].as_str().unwrap() {
                        "finalized" => 280,
                        number => number.parse::<U256>().unwrap().to(),
                    };
                    json!({"number": U256::from(number), "hash": l1_hash(number)})
                }
                "eth_call" => {
                    let pin = json!({"blockHash": l1_hash(HEAD), "requireCanonical": true});
                    assert_eq!(params[1], pin);
                    let to = serde_json::from_value(params[0]["to"].clone()).unwrap();
                    let input: Bytes = serde_json::from_value(params[0]["input"].clone()).unwrap();
                    json!(Bytes::from(call(to, &input)))
                }
                other => panic!("unexpected L1 method {other}"),
            };
            (200, json!({"jsonrpc":"2.0","id":request["id"],"result":result}))
        })
        .await;
        (RpcLandingSource::new(RootProvider::new_http(url), params()), seen)
    }

    /// The views of an Inbox at checkpoint 7, landed from 6, which landed from 2; `config_hash` and
    /// `checkpoint_hash` as given.
    fn inbox(config_hash: B256, checkpoint_hash: B256) -> impl Fn(Address, &[u8]) -> Vec<u8> {
        move |to, input| {
            assert_eq!(to, params().inbox);
            match input[..4].try_into().unwrap() {
                configHashCall::SELECTOR => config_hash.abi_encode(),
                lastCheckpointCall::SELECTOR => {
                    (7u64, checkpoint_hash, B256::repeat_byte(9)).abi_encode()
                }
                recoveryGenerationCall::SELECTOR => 3u64.abi_encode(),
                maxBatchBlocksCall::SELECTOR => 120u64.abi_encode(),
                landingsCall::SELECTOR => {
                    let height = U256::from_be_slice(&input[4..]).to::<u64>();
                    let (parent, comet) = match height {
                        7 => (6u64, B256::repeat_byte(0x77)),
                        6 => (2, B256::repeat_byte(0x66)),
                        _ => (0, B256::ZERO),
                    };
                    (parent, 3u64, B256::repeat_byte(height as u8), comet).abi_encode()
                }
                other => panic!("unexpected view {other:?}"),
            }
        }
    }

    #[tokio::test]
    async fn snapshot_reads_every_view_at_one_block() {
        let hash = B256::repeat_byte(7);
        let (l1, _) = l1(inbox(params().config_hash(), hash)).await;
        assert_eq!(
            l1.snapshot().await.unwrap(),
            LandingSnapshot {
                l1_block_hash: l1_hash(HEAD),
                l1_block_number: HEAD,
                l1_chain_id: U256::MAX,
                l2_chain_id: 167_001,
                inbox: params().inbox,
                generation: 3,
                checkpoint_height: 7,
                checkpoint_hash: hash,
                checkpoint_comet_hash: B256::repeat_byte(0x77),
                config_hash: params().config_hash(),
                max_batch_blocks: 120,
            }
        );
    }

    #[tokio::test]
    async fn an_inbox_of_another_deployment_or_without_a_start_is_a_configuration_error() {
        for (config_hash, checkpoint_hash, reason) in [
            (B256::ZERO, B256::repeat_byte(7), "configuration hash differs"),
            (params().config_hash(), B256::ZERO, "no Etna start"),
        ] {
            let (l1, _) = l1(inbox(config_hash, checkpoint_hash)).await;
            let error = l1.snapshot().await.unwrap_err();
            assert!(
                matches!(&error, LanderError::Configuration(m) if m.contains(reason)),
                "{error}"
            );
        }
        // An address without code answers every call with no data.
        let (l1, _) = l1(|_, _| vec![]).await;
        assert!(matches!(l1.snapshot().await, Err(LanderError::Configuration(_))));
    }

    /// Only the checkpoint and its ancestors through the parent links count.
    #[tokio::test]
    async fn landed_walks_the_parent_links() {
        let (l1, seen) = l1(inbox(params().config_hash(), B256::repeat_byte(7))).await;
        let snapshot = l1.snapshot().await.unwrap();
        for (height, expected, reads) in
            [(8, false, 0), (7, true, 1), (6, true, 2), (5, false, 2), (2, false, 3)]
        {
            seen.lock().unwrap().clear();
            assert_eq!(landed(&l1, &snapshot, height).await.unwrap(), expected, "{height}");
            assert_eq!(seen.lock().unwrap().len(), reads, "{height}");
        }
    }

    #[tokio::test]
    async fn a_reference_must_be_canonical_and_readable_by_the_inbox() {
        let snapshot = |number| LandingSnapshot {
            l1_block_hash: l1_hash(HEAD),
            l1_block_number: number,
            ..crate::test_utils::chain::Chain::new(0, 0).inbox()
        };
        let (l1, seen) = l1(|to, input| {
            assert_eq!(to, HISTORY_STORAGE_ADDRESS);
            // Block 40 has left the history contract's ring.
            if input == U256::from(40).to_be_bytes::<32>() { vec![0; 32] } else { input.to_vec() }
        })
        .await;
        assert_eq!(l1.finalized_number().await.unwrap(), 280);
        for (number, head, hash, usable) in [
            (280, HEAD, l1_hash(280), true),
            (44, HEAD, l1_hash(44), true),
            (43, HEAD, l1_hash(43), true),
            (40, HEAD, l1_hash(40), false),
            (280, HEAD, l1_hash(281), false),
            (HEAD, HEAD, l1_hash(HEAD), false),
            (280, 280 + REFERENCE_WINDOW, l1_hash(280), true),
            (280, 281 + REFERENCE_WINDOW, l1_hash(280), false),
        ] {
            seen.lock().unwrap().clear();
            let result = l1.validate_reference(&snapshot(head), number, hash).await;
            assert_eq!(result.is_ok(), usable, "{number} at {head}");
            assert!(usable || matches!(result, Err(LanderError::Stale(_))));
            if usable {
                let calls: Vec<Value> = seen.lock().unwrap().iter().map(Request::json).collect();
                let history = calls.iter().any(|call| call["method"] == "eth_call");
                assert_eq!(history, head - number > BLOCKHASH_WINDOW, "{number} at {head}");
            }
        }
    }

    #[tokio::test]
    async fn rpc_failures_are_temporary_and_never_render_endpoint_credentials() {
        let secret = "https://alice:password@example.invalid/?api_key=secret";
        for (status, reply) in [
            (200, json!({"jsonrpc":"2.0","id":0,"error":{"code":-32000,"message":secret}})),
            (503, json!(secret)),
            (200, json!(secret)),
        ] {
            let (url, _) = serve(move |_| (status, reply.clone())).await;
            let l1 = RpcLandingSource::new(RootProvider::new_http(url), params());
            let snapshot = crate::test_utils::chain::Chain::new(0, 0).inbox();
            for error in [
                l1.snapshot().await.unwrap_err(),
                l1.landing(&snapshot, 0).await.unwrap_err(),
                l1.finalized_number().await.unwrap_err(),
                l1.canonical_hash(1).await.unwrap_err(),
            ] {
                assert!(matches!(error, LanderError::Temporary(_)), "{error}");
                let text = error.to_string();
                assert!(!text.contains("password") && !text.contains("secret"), "{text}");
            }
        }
    }
}
