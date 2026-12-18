//! Canonical genesis and generation records.
use alloy_primitives::B256;
use serde::{Deserialize, Serialize};

/// The Etna genesis record read from the Inbox: the config hash (slot 252), S and `L1_0` from
/// generation 0's record and the start's hash from S's landing record.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenesisRecord {
    /// [`config_hash`](crate::params::config_hash) (slot 252).
    pub config_hash: B256,
    /// Start height S: 0 on a fresh network, the last Unzen height on a switch.
    pub genesis_height: u64,
    /// `L1_0`: the L1 block of the start write; the minimum anchor.
    pub l1_0: u64,
    /// L2 block hash at S, which commits its state root.
    pub genesis_hash: B256,
}

/// A generation's record (slot 258), written once.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenerationRecord {
    /// Start height o: S for generation 0, else the recovery start.
    pub start_height: u64,
    /// The L1 block that wrote the record.
    pub l1_number: u64,
    /// That block's timestamp, in Unix seconds; the CometBFT genesis time.
    pub l1_timestamp: u64,
    /// The fallback key list hash at writing; those keys sign o + 1 and o + 2.
    pub fallback_keys_hash: B256,
    /// Maximum anchor age in seconds: the Inbox implementation's value when the record was
    /// written.
    pub max_anchor_age: u64,
}
