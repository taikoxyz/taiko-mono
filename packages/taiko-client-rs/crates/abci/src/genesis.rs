//! The CometBFT genesis document of a generation, derived from its Inbox records
//! ([`crate::generation`]). The genesis validators are the generation keys, each at power 1.

use alloy_primitives::B256;

use crate::l1::{L1Error, WitnessError};

/// The CometBFT v0.40 `genesis.json` document.
mod doc;

pub use doc::{
    AbciParams, AuthorityParams, BLOCK_MAX_BYTES, BlockParams, EVIDENCE_MAX_AGE_DURATION,
    EVIDENCE_MAX_AGE_NUM_BLOCKS, EvidenceParams, GenesisConsensusParams, GenesisDoc,
    GenesisValidator, ValidatorParams, VersionParams, genesis_app_hash, validator_address,
};

/// Why a generation's start could not be read.
#[derive(Debug, thiserror::Error)]
pub enum GenesisError {
    /// The built-in chain parameters do not open the Inbox's configuration hash (slot 252).
    #[error("configuration hash {local} differs from the authenticated {proven}")]
    ConfigMismatch {
        /// [`ChainParams::config_hash`](crate::ChainParams::config_hash) of the local values.
        local: B256,
        /// Configuration hash proven at the own finalized L1 block.
        proven: B256,
    },
    /// An L1 read failed.
    #[error(transparent)]
    L1(#[from] L1Error),
    /// The generation's record names no L1 block: its start is not written.
    #[error("the generation's start is not written at the finalized L1 block")]
    StartNotWritten,
    /// The own L1's Inbox proofs do not show a valid start.
    #[error("generation start rejected: {0}")]
    Witness(Box<WitnessError>),
    /// The record's timestamp (Unix seconds) is not a valid CometBFT genesis time.
    #[error("L1 timestamp {0} is not a valid genesis time")]
    GenesisTime(u64),
    /// The own L1 gave no fallback key list with the generation record's hash.
    #[error("the generation key list {hash} is unavailable: {reason}")]
    FallbackKeysUnavailable {
        /// The generation record's `fallbackKeysHash`.
        hash: B256,
        /// What the own L1 answered.
        reason: String,
    },
}

impl From<WitnessError> for GenesisError {
    /// Boxes `e` into [`GenesisError::Witness`].
    fn from(e: WitnessError) -> Self {
        Self::Witness(Box::new(e))
    }
}
