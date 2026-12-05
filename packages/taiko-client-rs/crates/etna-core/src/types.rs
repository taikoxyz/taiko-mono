//! Canonical genesis and generation origin records.
use alloy_primitives::B256;
use serde::{Deserialize, Serialize};

/// The Etna genesis record read from the Inbox (slots 269, 272–274).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenesisRecord {
    /// [`config_hash`](crate::params::config_hash) (slot 269).
    pub config_hash: B256,
    /// Start height S: 0 on a fresh network, the last Unzen height on a switch.
    pub genesis_height: u64,
    /// `L1_0`: the L1 block of initialization; the minimum anchor.
    pub l1_0: u64,
    /// L2 block hash at S.
    pub genesis_hash: B256,
    /// L2 state root at S.
    pub genesis_state_root: B256,
}

/// A generation's timing word, copied from slot 282 into its origin record; it governs the whole
/// generation whatever slot 282 holds later.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GenerationTiming {
    /// `forcedInclusionDelay` (bits 0–47), in seconds.
    pub forced_inclusion_delay: u64,
    /// `maxAnchorAge` (bits 48–95), in seconds.
    pub max_anchor_age: u64,
}

impl GenerationTiming {
    /// The least `maxAnchorAge` a deployment may set, in seconds: three Ethereum epochs.
    pub const MIN_MAX_ANCHOR_AGE: u64 = 1152;

    /// Whether the values meet the deployment bounds; a zero word (a missing record) fails.
    pub fn is_valid(&self) -> bool {
        self.forced_inclusion_delay > 0 && self.max_anchor_age >= Self::MIN_MAX_ANCHOR_AGE
    }
}

/// A generation's origin record (slot 290), written once.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OriginRecord {
    /// Start height o: S for generation 0, else the recovery origin.
    pub start_height: u64,
    /// The L1 block that wrote the record.
    pub l1_number: u64,
    /// That block's timestamp, in Unix seconds; the CometBFT genesis time.
    pub l1_timestamp: u64,
    /// The fallback key list hash at writing; those keys sign o + 1 and o + 2.
    pub fallback_keys_hash: B256,
    /// The generation's timing.
    pub timing: GenerationTiming,
}

#[cfg(test)]
mod tests {
    use super::*;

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
