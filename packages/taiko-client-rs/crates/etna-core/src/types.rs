//! Canonical genesis and generation origin records.
use alloy_primitives::B256;
use serde::{Deserialize, Serialize};

/// The Etna genesis record read from the Inbox: the configuration hash (slot 269) and the start
/// write (slots 272–274). Unknown fields are refused, so a record saved with a removed parameter
/// is not silently migrated.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenesisRecord {
    /// The configuration hash (slot 269) over the L2 chain id, the staking proxy and U
    /// ([`config_hash`](crate::params::config_hash)).
    pub config_hash: B256,
    /// Etna start height S: zero on a fresh network, the last Unzen height on a switching network.
    pub genesis_height: u64,
    /// `L1_0`: L1 block number of initialization; the minimum anchor of every block.
    pub l1_0: u64,
    /// The start hash: the L2 block hash of the Etna start block (height S).
    pub genesis_hash: B256,
    /// The start state root: the L2 state root of the Etna start block.
    pub genesis_state_root: B256,
}

/// A generation's forced inclusion delay and maximum anchor age: the fifth word of its origin
/// record, a copy of the word Inbox slot 282 held when the start write or `recover` wrote the
/// record. Every block of the generation is checked with these two values, whatever slot 282
/// holds later; a later write to slot 282 applies only from the next origin record.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenerationTiming {
    /// `forcedInclusionDelay` (`D`, bits 0–47 of the word), in seconds: an entry is due once an
    /// anchor's timestamp reaches its own plus `D`.
    pub forced_inclusion_delay: u64,
    /// `maxAnchorAge` (bits 48–95 of the word), in seconds: a block's timestamp may exceed its
    /// anchor's by at most this.
    pub max_anchor_age: u64,
}

impl GenerationTiming {
    /// The least `maxAnchorAge` a deployment may set, in seconds: three Ethereum epochs.
    pub const MIN_MAX_ANCHOR_AGE: u64 = 1152;

    /// Whether the two values meet the deployment bounds a node can check: a positive forced
    /// inclusion delay and a maximum anchor age of at least [`Self::MIN_MAX_ANCHOR_AGE`]. A zero
    /// word, as a missing record reads, fails both.
    pub fn is_valid(&self) -> bool {
        self.forced_inclusion_delay > 0 && self.max_anchor_age >= Self::MIN_MAX_ANCHOR_AGE
    }
}

/// A generation's fixed origin record: the five words the Inbox stores for it at slot 290,
/// written once by the start write for generation 0 and by `recover` for every later one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OriginRecord {
    /// The generation's start height o: S for generation 0, the recovery origin c after a
    /// governance recovery.
    pub start_height: u64,
    /// The L1 block that wrote the record: `L1_0` for generation 0, the block that executed
    /// `recover` after a recovery.
    pub l1_number: u64,
    /// That L1 block's timestamp, in Unix seconds: the generation's CometBFT genesis time.
    pub l1_timestamp: u64,
    /// The Inbox's fallback key list hash when the record was written: the keys whose list
    /// hashes to it sign o + 1 and o + 2, each at power 1, whatever the Inbox's list is later.
    pub fallback_keys_hash: B256,
    /// The fifth word: the forced inclusion delay and maximum anchor age every block of the
    /// generation is checked with.
    pub timing: GenerationTiming,
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The bounds: a positive delay and a maximum anchor age of at least 1152 s, each checked
    /// at its boundary, and a zero word fails.
    #[test]
    fn generation_timing_bounds() {
        let timing = |forced_inclusion_delay, max_anchor_age| GenerationTiming {
            forced_inclusion_delay,
            max_anchor_age,
        };
        assert!(timing(1, 1152).is_valid());
        assert!(timing(u64::MAX, u64::MAX).is_valid());
        assert!(!timing(0, 1152).is_valid());
        assert!(!timing(1, 1151).is_valid());
        assert!(!timing(0, 0).is_valid());
    }
}
