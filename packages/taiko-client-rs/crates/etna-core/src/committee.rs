//! The signing-set decision: at block H, which set signs H + 2 (the usable candidate snapshot,
//! else the fallback keys), and the validator updates that install it.
//!
//! An unusable candidate is never a fault. Callers apply the first-two-blocks rule and
//! authenticate every input themselves.

use crate::{
    fallback::FallbackKeys, key::ConsensusKey, params::MAX_SET_MEMBERS, staking::StakingWords,
};
use alloc::{collections::BTreeMap, vec::Vec};
use alloy_primitives::{B256, U256, ruint::UintTryFrom};
use serde::{Deserialize, Serialize};

/// CometBFT's `MaxTotalVotingPower`, `(2^63 − 1) / 8`.
pub const MAX_TOTAL_POWER: u64 = (i64::MAX as u64) / 8;

/// Where the set that signs a block comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SignerSource {
    /// The usable candidate snapshot.
    Candidate,
    /// The DAO fallback key set, each key at power 1.
    Fallback,
}

/// The set that signs a block, and where it comes from.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignerSet {
    /// Whether the candidate or the fallback key set signs.
    pub source: SignerSource,
    /// Keys and powers in ascending key order; a valid CometBFT set.
    pub members: Vec<(ConsensusKey, u64)>,
}

/// The first usability condition a candidate fails, in check order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Unusable {
    /// The minimum total stake is `2^256 − 1`: the DAO forces the fallback keys.
    MinTotalStakeMax,
    /// `snapshotHeight` is not the height: that block's block-start call did not write it.
    StaleSnapshot,
    /// `snapshotTotalStake` is below the minimum total stake.
    BelowMinTotalStake,
    /// The records form no valid set.
    InvalidSet,
}

/// Whether the candidate's header words pass, so its records decide; when false a caller need not
/// read the records.
pub fn needs_records(
    height: u64,
    snapshot_height: U256,
    total_stake: U256,
    min_total_stake: U256,
) -> bool {
    check_header(height, snapshot_height, total_stake, min_total_stake).is_ok()
}

/// [`candidate_members`], or `None` when unusable.
pub fn usable_candidate(
    height: u64,
    words: &StakingWords,
    min_total_stake: U256,
) -> Option<Vec<(ConsensusKey, u64)>> {
    candidate_members(height, words, min_total_stake).ok()
}

/// The members of a usable candidate in ascending key order, or the first condition it fails.
/// All 128 records count whatever the contract's seat limit; powers are used as stored, and no
/// record is dropped or rescaled to make the set valid.
pub fn candidate_members(
    height: u64,
    words: &StakingWords,
    min_total_stake: U256,
) -> Result<Vec<(ConsensusKey, u64)>, Unusable> {
    check_header(height, words.snapshot_height, words.total_stake, min_total_stake)?;
    let mut members = Vec::new();
    for [x, packed] in &words.records {
        if x.is_zero() && packed.is_zero() {
            continue;
        }
        members.push(decode_member(*x, *packed).ok_or(Unusable::InvalidSet)?);
    }
    members.sort_unstable();
    let distinct = members.windows(2).all(|pair| pair[0].0 != pair[1].0);
    // At most 128 powers below 2^64 each: the exact sum fits a u128.
    let total: u128 = members.iter().map(|(_, power)| u128::from(*power)).sum();
    if distinct &&
        (1..=MAX_SET_MEMBERS).contains(&members.len()) &&
        total <= u128::from(MAX_TOTAL_POWER)
    {
        Ok(members)
    } else {
        Err(Unusable::InvalidSet)
    }
}

/// The first header condition the snapshot fails, in [`Unusable`]'s order.
fn check_header(
    height: u64,
    snapshot_height: U256,
    total_stake: U256,
    min_total_stake: U256,
) -> Result<(), Unusable> {
    if min_total_stake == U256::MAX {
        Err(Unusable::MinTotalStakeMax)
    } else if snapshot_height != U256::from(height) {
        Err(Unusable::StaleSnapshot)
    } else if total_stake < min_total_stake {
        Err(Unusable::BelowMinTotalStake)
    } else {
        Ok(())
    }
}

/// The set that signs `height + 2`: the usable candidate, else `fallback` at power 1.
pub fn decide(
    height: u64,
    words: &StakingWords,
    min_total_stake: U256,
    fallback: &FallbackKeys,
) -> SignerSet {
    match usable_candidate(height, words, min_total_stake) {
        Some(members) => SignerSet { source: SignerSource::Candidate, members },
        None => SignerSet { source: SignerSource::Fallback, members: fallback.validator_set() },
    }
}

/// The updates that turn `old` into `new`, sorted by key: leaving keys at power 0, new or changed
/// keys at their new power. A key in both sets is re-weighted by one entry, never removed.
pub fn validator_updates(
    old: &[(ConsensusKey, u64)],
    new: &[(ConsensusKey, u64)],
) -> Vec<(ConsensusKey, u64)> {
    let (old, new): (BTreeMap<_, _>, BTreeMap<_, _>) =
        (old.iter().copied().collect(), new.iter().copied().collect());
    let mut updates: BTreeMap<ConsensusKey, u64> =
        old.keys().filter(|key| !new.contains_key(*key)).map(|key| (*key, 0)).collect();
    updates.extend(new.into_iter().filter(|(key, power)| old.get(key) != Some(power)));
    updates.into_iter().collect()
}

/// The member of a non-empty seat record, or `None` when it is malformed.
fn decode_member(x: U256, packed: U256) -> Option<(ConsensusKey, u64)> {
    let prefix = packed.byte(0);
    let power = (packed >> 8usize).wrapping_to::<u64>();
    if packed != U256::from(prefix) | (U256::from(power) << 8usize) || power == 0 {
        return None;
    }
    let mut bytes = [0u8; 33];
    bytes[0] = prefix;
    bytes[1..].copy_from_slice(&x.to_be_bytes::<32>());
    Some((ConsensusKey::from_slice(&bytes).ok()?, power))
}

/// The `abi.encode` word of an unsigned integer.
pub fn word<T>(value: T) -> B256
where
    U256: UintTryFrom<T>,
{
    B256::from(U256::from(value))
}

/// A `bytes32` domain tag: `name` (at most 32 bytes) right-padded with zeros.
pub const fn tag(name: &[u8]) -> B256 {
    let mut out = [0u8; 32];
    let mut i = 0;
    while i < name.len() {
        out[i] = name[i];
        i += 1;
    }
    B256::new(out)
}

#[cfg(test)]
#[path = "committee_tests.rs"]
mod tests;
