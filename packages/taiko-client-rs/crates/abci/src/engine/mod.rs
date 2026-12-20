//! The execution-layer side of the app: the [`Engine`] trait the ABCI handlers drive and its
//! JSON-RPC implementation [`RpcEngine`].

use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, U256};
use async_trait::async_trait;

use crate::envelope::ExecutionBlock;

/// Payload ⇄ [`ExecutionBlock`] conversion (pure).
pub mod convert;
/// [`Engine`] over the `rpc` crate's Engine API wrappers and an L2 JSON-RPC provider.
pub mod rpc_engine;
/// Hash-pinned reads of the `EtnaStaking` candidate snapshot and key-to-seat words.
pub mod staking;

pub use convert::{block_from_payload, rebuild_attributes};
pub use rpc_engine::RpcEngine;

/// The execution engine's verdict on a payload or forkchoice update.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PayloadVerdict {
    /// `VALID`.
    Valid,
    /// `INVALID` with the engine's `validationError` (or `"INVALID"`).
    Invalid(String),
    /// `SYNCING` or `ACCEPTED`: the engine could not execute the block yet.
    Syncing,
}

impl std::fmt::Display for PayloadVerdict {
    /// Renders the Engine API status and, for INVALID, its diagnostic reason.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Valid => f.write_str("VALID"),
            Self::Invalid(reason) => write!(f, "INVALID: {reason}"),
            Self::Syncing => f.write_str("SYNCING"),
        }
    }
}

/// The Engine API operations the ABCI app needs from its execution engine.
#[async_trait]
pub trait Engine: Send + Sync + 'static {
    /// Fails unless the engine serves every Engine API method this client calls.
    async fn check_capabilities(&self) -> Result<(), EngineError>;

    /// Builds a block on `parent_hash`; `attrs` must carry a `parentBeaconBlockRoot`.
    async fn build_block(
        &self,
        parent_hash: B256,
        attrs: TaikoPayloadAttributes,
    ) -> Result<ExecutionBlock, EngineError>;

    /// Executes `block` and reports the engine's verdict. A block carries only the hash of its
    /// block access list, so the engine first rebuilds it from its own inputs to learn the list.
    async fn new_payload(&self, block: &ExecutionBlock) -> Result<PayloadVerdict, EngineError>;

    /// Moves forkchoice without a build (`B256::ZERO` = unknown); returns the verdict on `head`.
    async fn forkchoice(
        &self,
        head: B256,
        safe: B256,
        finalized: B256,
    ) -> Result<PayloadVerdict, EngineError>;

    /// The engine's canonical header at `number`, hash-checked; `None` if it has none.
    async fn header_by_number(&self, number: u64) -> Result<Option<Header>, EngineError>;

    /// The hash-checked finalized EL header; never changes forkchoice.
    async fn finalized_header(&self) -> Result<Option<Header>, EngineError>;

    /// Proves `proxy`'s EIP-1967 implementation slot at EL block `hash`. An unservable proof is
    /// a retryable [`EngineError::Transport`]. `None` (the default) keeps switch trust closed.
    async fn proxy_implementation(
        &self,
        proxy: Address,
        hash: B256,
        state_root: B256,
    ) -> Result<Option<Address>, EngineError> {
        let _ = (proxy, hash, state_root);
        Ok(None)
    }

    /// The words at `slots` of `address` in the post-state of canonical EL block `hash`, in
    /// order. Pinned by hash so replays read the same state. Unproven; a missing block is a
    /// retryable [`EngineError::Transport`], a wrong-shaped answer [`EngineError::BadReply`].
    async fn storage_at(
        &self,
        address: Address,
        slots: &[B256],
        hash: B256,
    ) -> Result<Vec<U256>, EngineError>;

    /// Probes whether the EL still holds the state at `hash`; a hint, not a build guarantee.
    async fn historical_state_available(&self, hash: B256) -> Result<bool, EngineError>;
}

/// Why an Engine API exchange or a payload conversion failed.
///
/// [`EngineError::BlockHashMismatch`] through [`EngineError::UndecodableTransaction`] mean the
/// block is malformed (a peer's block is invalid); the rest are local faults.
#[derive(Debug, thiserror::Error, Clone, PartialEq, Eq)]
pub enum EngineError {
    /// The header rebuilt from a payload does not hash to the payload's `blockHash`.
    #[error("payload block hash {expected} differs from the rebuilt header hash {computed}")]
    BlockHashMismatch {
        /// The `blockHash` the payload claims.
        expected: B256,
        /// `keccak256(rlp(header))` of the header rebuilt from the payload.
        computed: B256,
    },
    /// The payload carries withdrawals; Etna blocks have none. The value is how many.
    #[error("payload carries {0} withdrawals, expected none")]
    Withdrawals(usize),
    /// The payload's blob gas fields are not both zero; Etna blocks carry no blobs.
    #[error(
        "payload blob gas must be zero, got blob_gas_used {blob_gas_used} and excess_blob_gas \
         {excess_blob_gas}"
    )]
    BlobGas {
        /// The payload's `blobGasUsed`.
        blob_gas_used: u64,
        /// The payload's `excessBlobGas`.
        excess_blob_gas: u64,
    },
    /// The payload's `baseFeePerGas` does not fit in a `u64` header field.
    #[error("base fee {0} does not fit in u64")]
    BaseFeeOverflow(U256),
    /// The named header field is not what alethia-reth assembles for an Etna block.
    #[error("header field `{0}` is not Etna-shaped")]
    NotEtnaShaped(&'static str),
    /// The transaction at this index is not one canonical EIP-2718 transaction.
    #[error("transaction {0} does not decode")]
    UndecodableTransaction(usize),
    /// Transport failure (unreachable, broken connection, HTTP error, non-JSON body); transient.
    #[error("engine RPC transport failed: {0}")]
    Transport(String),
    /// The engine answered with a JSON-RPC error object ([`EngineError::is_retryable`]).
    #[error("{call} answered JSON-RPC error {code}: {message}")]
    ErrorReply {
        /// The method and the endpoint it was sent to.
        call: String,
        /// The JSON-RPC error code.
        code: i64,
        /// The JSON-RPC error message.
        message: String,
    },
    /// The rebuild of a received block ([`Engine::new_payload`]) failed with a retryable
    /// [`EngineError::ErrorReply`]. alethia-reth answers a build that fails on the block's own
    /// inputs, such as a block access list over the EIP-7928 item limit, with the same `-32603`
    /// as a provider fault, so `ProcessProposal` retries it only
    /// [`REBUILD_ATTEMPTS`](crate::app::REBUILD_ATTEMPTS) times.
    #[error("the engine refused to rebuild the block: {0}")]
    RebuildRefused(Box<EngineError>),
    /// The reply (or the request) could not be decoded (encoded); repeats on retry.
    #[error("engine RPC gave no usable reply: {0}")]
    BadReply(String),
    /// The engine client cannot be used (URL scheme, JWT secret, missing methods).
    #[error("engine setup failed: {0}")]
    Setup(String),
    /// A forkchoice update returned no payload ID; keeps the verdict to tell INVALID apart.
    #[error("engine did not start a payload build: {0}")]
    BuildNotStarted(PayloadVerdict),
    /// The engine reported a block hash its own header does not hash to.
    #[error("engine block {number} reported hash {reported}, but its header hashes to {computed}")]
    HeaderHashMismatch {
        /// The requested block number.
        number: u64,
        /// The `hash` field of the RPC response.
        reported: B256,
        /// `keccak256(rlp(header))` of the returned header fields.
        computed: B256,
    },
    /// The engine answered a request for block `requested` with block `got`.
    #[error("requested engine block {requested}, the engine answered block {got}")]
    HeaderNumberMismatch {
        /// The requested block number.
        requested: u64,
        /// The block number of the answer.
        got: u64,
    },
}

impl EngineError {
    /// Whether the own EL returned malformed or contradictory data that needs repair.
    pub const fn is_integrity_failure(&self) -> bool {
        matches!(
            self,
            Self::BadReply(_) | Self::HeaderHashMismatch { .. } | Self::HeaderNumberMismatch { .. }
        )
    }

    /// Whether an ordinary EL call may succeed on retry.
    ///
    /// | Error                                      | Retryable | Meaning                         |
    /// | ------------------------------------------ | --------- | ------------------------------- |
    /// | [`Transport`](Self::Transport)             | yes       | the exchange itself failed      |
    /// | `ErrorReply` `-38100`                      | no        | parent history pruned; repair  |
    /// | `ErrorReply` `-38001..=-38005`             | no        | Engine API verdict on the call  |
    /// | `ErrorReply` `-32700`, `-32600..=-32602`   | no        | the call itself is malformed    |
    /// | `ErrorReply` `-32603`                      | yes       | internal error                  |
    /// | `ErrorReply` `-32099..=-32000`             | yes       | implementation-defined error    |
    /// | `ErrorReply`, any other code               | yes       | unknown, so not a known verdict |
    /// | [`RebuildRefused`](Self::RebuildRefused)   | yes       | a retryable rebuild reply       |
    /// | [`BadReply`](Self::BadReply)               | no        | JSON of the wrong shape         |
    /// | every other variant                        | no        | malformed block, setup, verdict |
    ///
    /// reth answers `-32603` on shutdown and provider faults, and alethia-reth also when a
    /// rebuild fails on the block's own inputs ([`RebuildRefused`](Self::RebuildRefused)).
    pub const fn is_retryable(&self) -> bool {
        match self {
            Self::Transport(_) | Self::RebuildRefused(_) => true,
            Self::ErrorReply { code, .. } => {
                !matches!(*code, -38100 | -38005..=-38001 | -32700 | -32602..=-32600)
            }
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reply(code: i64) -> EngineError {
        EngineError::ErrorReply {
            call: "engine_x at http://el.test/".into(),
            code,
            message: "m".into(),
        }
    }

    #[test]
    fn is_retryable_follows_the_error_class_table() {
        for code in [-38001, -38002, -38003, -38004, -38005, -32700, -32600, -32601, -32602] {
            assert!(!reply(code).is_retryable(), "{code} is a verdict on the call");
        }
        for code in [
            -32603,
            -32000,
            -32001,
            -32050,
            -32099,
            -38000,
            -38006,
            -32604,
            -32100,
            -32768,
            -1,
            0,
            3,
            i64::MIN,
            i64::MAX,
        ] {
            assert!(reply(code).is_retryable(), "{code} is transient or unknown");
        }
        assert!(EngineError::Transport("connection refused".into()).is_retryable());
        for error in [
            EngineError::BadReply("null".into()),
            EngineError::Setup("jwt".into()),
            EngineError::BuildNotStarted(PayloadVerdict::Syncing),
            EngineError::NotEtnaShaped("withdrawals_root"),
            EngineError::UndecodableTransaction(0),
            EngineError::Withdrawals(1),
            EngineError::BlobGas { blob_gas_used: 1, excess_blob_gas: 0 },
            EngineError::BaseFeeOverflow(U256::MAX),
            EngineError::BlockHashMismatch { expected: B256::ZERO, computed: B256::ZERO },
            EngineError::HeaderHashMismatch {
                number: 1,
                reported: B256::ZERO,
                computed: B256::ZERO,
            },
        ] {
            assert!(!error.is_retryable(), "{error:?}");
        }
    }
}

#[cfg(test)]
mod v1_pruning_tests {
    use super::*;
    #[test]
    fn v1_pruned_parent_is_definitive() {
        let err = EngineError::ErrorReply {
            call: "engine_forkchoiceUpdatedV4".into(),
            code: -38100,
            message: "pruned parent".into(),
        };
        assert!(!err.is_retryable());
    }
}
