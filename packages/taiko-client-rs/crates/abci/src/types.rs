//! Plain data shared across the `abci` modules. No I/O.
//!
//! Witness-carried types are RLP lists of their fields in declaration order.

use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_rlp::{RlpDecodable, RlpEncodable};
use serde::{Deserialize, Serialize};

/// One EIP-1186 storage proof; RLP `[slot, value, proof_nodes]`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, RlpEncodable, RlpDecodable)]
pub struct StorageProof {
    /// The un-hashed 32-byte storage slot; the storage-trie key is `keccak256(slot)`.
    pub slot: B256,
    /// The 32-byte storage word at `slot`. Zero iff the proof is an exclusion proof.
    pub value: U256,
    /// RLP-encoded storage-trie nodes, root first.
    pub proof: Vec<Bytes>,
}

/// EIP-1186 proof of one L1 account and a fixed list of its storage slots.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, RlpEncodable, RlpDecodable)]
pub struct AccountWitness {
    /// The proven account; the state-trie key is `keccak256(address)`.
    pub address: Address,
    /// Account nonce.
    pub nonce: u64,
    /// Account balance, in wei.
    pub balance: U256,
    /// Root of the account's storage trie.
    pub storage_root: B256,
    /// `keccak256` of the account's code.
    pub code_hash: B256,
    /// RLP-encoded state-trie nodes, root first.
    pub account_proof: Vec<Bytes>,
    /// Storage proofs, in exactly the slot order the verifier expects (no extras, no gaps).
    pub storage: Vec<StorageProof>,
}

/// Inbox facts proven by an anchor (or genesis) witness.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InboxFacts {
    /// Authenticated packed rules schedule (slot 260): four low-order uint48 fields.
    pub rules_schedule: U256,
    /// `recoveryGeneration` (slot 251).
    pub recovery_generation: u64,
    /// `lastCheckpoint.height` (slot 253).
    pub last_checkpoint_height: u64,
    /// `lastCheckpoint.blockHash` (slot 254).
    pub last_checkpoint_hash: B256,
    /// `fallbackKeysHash` (slot 255), the whole word.
    pub fallback_keys_hash: B256,
    /// `minTotalStake` (slot 256), the whole word, never masked; 2^256 − 1 makes no candidate
    /// usable.
    pub min_total_stake: U256,
}

/// A generation's five-word generation record (slot 258).
pub use etna_core::types::GenerationRecord;
/// The Etna genesis record read from the Inbox (slots 252, 257 and 258).
pub use etna_core::types::GenesisRecord;

/// The L1 anchor a block uses: the L1 header facts plus the Inbox facts proven at it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AnchorState {
    /// L1 block number `n` of the anchor.
    pub number: u64,
    /// L1 block hash: `keccak256` of the raw L1 header.
    pub hash: B256,
    /// L1 state root; also the L2 block's `parentBeaconBlockRoot`.
    pub state_root: B256,
    /// L1 block timestamp, in seconds since the Unix epoch.
    pub timestamp: u64,
    /// Inbox facts proven against `state_root`.
    pub inbox: InboxFacts,
}

/// Summary of the committed L2 parent block needed to derive the next header.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParentInfo {
    /// L2 block number (== CometBFT height).
    pub number: u64,
    /// L2 block hash.
    pub hash: B256,
    /// Block timestamp, in seconds since the Unix epoch.
    pub timestamp: u64,
    /// Block gas limit, in gas.
    pub gas_limit: u64,
    /// Gas used by the block, in gas.
    pub gas_used: u64,
    /// Base fee per gas, in wei.
    pub base_fee: u64,
    /// Parent `difficulty` for `mixHash`, which can be nonzero at the Unzen switch.
    pub difficulty: U256,
    /// Timestamp of the parent's parent, in seconds (EIP-4396 base-fee input).
    pub grandparent_timestamp: u64,
}
