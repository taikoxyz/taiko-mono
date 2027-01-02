//! The same test-only exchange format in the ABCI and lander crates.
use alloy_primitives::{Address, B256, Bytes, U256};
use serde::{Deserialize, Serialize};

#[derive(Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Prefix {
    pub l1: U256,
    pub l2: u64,
    pub inbox: Address,
    pub config: B256,
    pub generation: u64,
    pub chain_id: String,
    /// Candidate mock header hashes for L1 66 through 69.
    pub headers: [B256; 4],
    /// Committed ABCI envelopes and the corresponding fixture Comet hashes at 1 through 3.
    pub blocks: [(Bytes, B256); 3],
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Poll {
    pub reply: u64,
    pub reads: u64,
    pub proofs: u64,
    pub sends: u64,
    pub held: u64,
    pub result: u64,
    pub receipt: u64,
    pub latest: u64,
    pub pin: B256,
    pub checkpoint: u64,
    pub parent: u64,
    pub height: u64,
    pub el: B256,
    pub comet: B256,
    pub state_root: B256,
}
