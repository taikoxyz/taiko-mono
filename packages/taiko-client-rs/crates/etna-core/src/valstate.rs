//! Stock CometBFT v0.40.1 validator-set arithmetic, committed in the app's `app_hash`.
//!
//! The private helpers port `types/validator_set.go` one for one, including its int64 wrapping,
//! clipping and division. The `/validators` RPC rescales once per rebuild, not per height, so it
//! is no reference for this state. Guests never compute it.

use crate::{
    committee::{tag, word},
    key::ConsensusKey,
};
use alloc::vec::Vec;
use alloy_primitives::{Address, B256, keccak256};
use serde::{Deserialize, Serialize};

#[cfg(test)]
#[path = "valstate_vectors.rs"]
mod stock_vectors;

/// CometBFT's `MaxTotalVotingPower`, `MaxInt64 / 8`: the largest power and total power.
const MAX_TOTAL_VOTING_POWER: i64 = i64::MAX / 8;

/// CometBFT's `PriorityWindowSizeFactor`: priorities are rescaled into `2 · total power`.
const PRIORITY_WINDOW_SIZE_FACTOR: i64 = 2;

/// `bytes32("ETNA_VAL_STATE_V1")`: the domain tag of the validator-state preimage.
const VAL_STATE_TAG: B256 = tag(b"ETNA_VAL_STATE_V1");

/// `bytes32("ETNA_APP_HASH_V1")`: the domain tag of the app hash.
const APP_HASH_TAG: B256 = tag(b"ETNA_APP_HASH_V1");

/// The preimage's head words: the tag, the height, and an offset and a proposer index per set.
const HEAD_WORDS: usize = 6;

/// The ABI words of one `ValEntry`: ckPrefix, ckX, votingPower and proposerPriority.
const ENTRY_WORDS: usize = 4;

/// One validator of a set: its key, voting power and proposer priority.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ValEntry {
    /// The validator's consensus key.
    pub key: ConsensusKey,
    /// CometBFT's int64 voting power, positive in every set.
    pub power: i64,
    /// CometBFT's int64 proposer priority.
    pub priority: i64,
}

/// A CometBFT validator set with its stored proposer.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ValSet {
    /// The validators in CometBFT order: power descending, then `key.address()` ascending.
    pub entries: Vec<ValEntry>,
    /// The index in `entries` of the set's stored proposer (`ValidatorSet.Proposer`).
    pub proposer: usize,
}

impl ValSet {
    /// The keys and voting powers of the set, in its CometBFT order.
    pub fn members(&self) -> Vec<(ConsensusKey, u64)> {
        self.entries.iter().map(|entry| (entry.key, entry.power as u64)).collect()
    }

    /// The header `ValidatorsHash` of the set: keys and powers only, in entry order.
    pub fn validators_hash(&self) -> Result<B256, crate::key::KeyError> {
        crate::validator::validators_hash_in_order(
            self.entries.iter().map(|entry| (entry.key, entry.power as u64)),
        )
    }
}

/// The validator state stock CometBFT holds after committing `height`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ValState {
    /// The committed height.
    pub height: u64,
    /// `State.Validators`, which signs `height + 1`.
    pub current: ValSet,
    /// `State.NextValidators`, which signs `height + 2`.
    pub next: ValSet,
}

/// A change set or genesis CometBFT rejects, or a malformed preimage. CometBFT halts on the
/// change-set and genesis errors, so callers must treat them as safety halts.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ValStateError {
    /// Two changes name the same validator.
    #[error("duplicate validator update for {key}")]
    Duplicate {
        /// The repeated key.
        key: ConsensusKey,
    },
    /// A power is negative as CometBFT's int64, i.e. a `u64` power of 2^63 or more.
    #[error("validator {key} has negative power {power}")]
    NegativePower {
        /// The validator's key.
        key: ConsensusKey,
        /// The power as CometBFT reads it.
        power: i64,
    },
    /// A power exceeds `MaxTotalVotingPower`.
    #[error("validator {key} power {power} exceeds {MAX_TOTAL_VOTING_POWER}")]
    PowerOverflow {
        /// The validator's key.
        key: ConsensusKey,
        /// The power.
        power: i64,
    },
    /// A removal names a validator that is not in the set.
    #[error("removal of {key}, which is not in the set")]
    UnknownRemoval {
        /// The removed key.
        key: ConsensusKey,
    },
    /// The result would be an empty set.
    #[error("the validator set would be empty")]
    EmptySet,
    /// The total power would exceed `MaxTotalVotingPower`.
    #[error("the total voting power would exceed {MAX_TOTAL_VOTING_POWER}")]
    TotalOverflow,
    /// A genesis member has power zero, which `NewValidatorSet` refuses.
    #[error("genesis validator {key} has power zero")]
    ZeroGenesisPower {
        /// The member's key.
        key: ConsensusKey,
    },
    /// The bytes are not a canonical preimage.
    #[error("malformed validator-state preimage: {0}")]
    Malformed(&'static str),
}

impl ValState {
    /// CometBFT's genesis state at `height` (`state.MakeGenesisState`).
    pub fn genesis(height: u64, members: &[(ConsensusKey, u64)]) -> Result<Self, ValStateError> {
        // CometBFT refuses to start from an empty set.
        if members.is_empty() {
            return Err(ValStateError::EmptySet);
        }
        let mut current = ValidatorSet::default();
        current.update_with_change_set(members, false)?;
        let current_proposer = current.increment_proposer_priority();
        let mut next = current.clone();
        let next_proposer = next.increment_proposer_priority();
        Ok(Self {
            height,
            current: current.into_val_set(current_proposer),
            next: next.into_val_set(next_proposer),
        })
    }

    /// The state after `height + 1`, whose FinalizeBlock returned `updates` (`updateState`).
    pub fn advance(&self, updates: &[(ConsensusKey, u64)]) -> Result<Self, ValStateError> {
        self.clone().advance_all([updates])
    }

    /// [`Self::advance`] once per item of `updates`. Derives each member's address once instead of
    /// at every height, because each derivation decompresses a key.
    pub fn advance_all<'a>(
        mut self,
        updates: impl IntoIterator<Item = &'a [(ConsensusKey, u64)]>,
    ) -> Result<Self, ValStateError> {
        let mut next = ValidatorSet::from_val_set(&self.next);
        for updates in updates {
            if !updates.is_empty() {
                next.update_with_change_set(updates, true)?;
            }
            // IncrementProposerPriority panics on an empty set; CometBFT never holds one.
            if next.validators.is_empty() {
                return Err(ValStateError::EmptySet);
            }
            let proposer = next.increment_proposer_priority();
            self = Self {
                height: self.height + 1,
                // Copy() keeps the stored proposer.
                current: self.next,
                next: next.clone().into_val_set(proposer),
            };
        }
        Ok(self)
    }

    /// The validator-state preimage. Only states with positive powers decode back.
    pub fn encode(&self) -> Vec<u8> {
        let set_words = |set: &ValSet| 1 + ENTRY_WORDS * set.entries.len();
        let next_offset = 32 * (HEAD_WORDS + set_words(&self.current));
        let mut out = Vec::with_capacity(next_offset + 32 * set_words(&self.next));
        let mut push = |w: B256| out.extend_from_slice(w.as_slice());
        push(VAL_STATE_TAG);
        push(word(self.height));
        push(word(32 * HEAD_WORDS));
        push(word(self.current.proposer));
        push(word(next_offset));
        push(word(self.next.proposer));
        for set in [&self.current, &self.next] {
            push(word(set.entries.len()));
            for e in &set.entries {
                push(word(e.key.prefix()));
                push(e.key.x());
                push(word(e.power as u64));
                push(int64_word(e.priority));
            }
        }
        out
    }

    /// The `valStateHash`: the keccak256 of [`Self::encode`].
    pub fn hash(&self) -> B256 {
        keccak256(self.encode())
    }

    /// The state whose [`Self::encode`] is exactly `bytes`, with valid keys, positive powers,
    /// sets in CometBFT order without repeats, and proposer indexes in range.
    pub fn decode(bytes: &[u8]) -> Result<Self, ValStateError> {
        let (words, []) = bytes.as_chunks::<32>() else {
            return Err(ValStateError::Malformed("not a whole number of words"));
        };
        let Some((head, mut rest)) = words.split_first_chunk::<HEAD_WORDS>() else {
            return Err(ValStateError::Malformed("truncated head"));
        };
        // The high bytes of every word, the tag and the offsets are checked by re-encoding.
        let state = Self {
            height: low_u64(&head[1]),
            current: decode_set(&mut rest, low_u64(&head[3]))?,
            next: decode_set(&mut rest, low_u64(&head[5]))?,
        };
        if state.encode() != bytes {
            return Err(ValStateError::Malformed("not the canonical encoding"));
        }
        Ok(state)
    }
}

/// The `app_hash` after height x (carried by header x + 1): x's EL block hash and the
/// [`ValState::hash`] of the state after x, tagged and hashed as three words.
pub fn app_hash(block_hash: B256, val_state_hash: B256) -> B256 {
    keccak256([APP_HASH_TAG.as_slice(), block_hash.as_slice(), val_state_hash.as_slice()].concat())
}

/// `members` as `NewValidatorSet` holds them before any proposer round, at priority 0; refuses
/// what `NewValidatorSet` refuses.
pub fn comet_order(members: &[(ConsensusKey, u64)]) -> Result<Vec<ValEntry>, ValStateError> {
    let mut set = ValidatorSet::default();
    set.update_with_change_set(members, false)?;
    Ok(set
        .validators
        .into_iter()
        .map(|v| ValEntry { key: v.key, power: v.power, priority: 0 })
        .collect())
}

/// What stock `LoadValidators` rebuilds `steps` blocks after a stored `set`: one rescale, then
/// `steps` proposer rounds.
#[cfg(test)]
fn stock_lookup(set: &ValSet, steps: u64) -> ValSet {
    assert!(steps > 0, "IncrementProposerPriority needs a positive count");
    let mut vals = ValidatorSet::from_val_set(set);
    vals.rescale_priorities(PRIORITY_WINDOW_SIZE_FACTOR.wrapping_mul(vals.total_voting_power()));
    vals.shift_by_avg_proposer_priority();
    let mut proposer = 0;
    for _ in 0..steps {
        proposer = vals.increment_once();
    }
    vals.into_val_set(proposer)
}

/// A four-member state at `height` whose priority spread exceeds the rescale window.
#[cfg(test)]
fn spec_5c_state(height: u64) -> ValState {
    use crate::test_utils::test_key;
    let mut big = [test_key(1), test_key(2), test_key(3)];
    big.sort_by_key(|k| k.address());
    let [a, b, c] = big;
    let entry = |key, power, priority| ValEntry { key, power, priority };
    let set = ValSet {
        entries: vec![
            entry(a, 33, -26),
            entry(b, 33, 71),
            entry(c, 33, 67),
            entry(test_key(4), 1, -110),
        ],
        proposer: 1,
    };
    ValState { height, current: set.clone(), next: set }
}

/// Reads one set from the front of `rest`. Only the low eight bytes of each integer word are
/// read; the caller's re-encoding checks the rest.
fn decode_set(rest: &mut &[[u8; 32]], proposer: u64) -> Result<ValSet, ValStateError> {
    let (length, tail) = rest.split_first().ok_or(ValStateError::Malformed("truncated set"))?;
    let len = usize::try_from(low_u64(length))
        .ok()
        .filter(|&len| len <= tail.len() / ENTRY_WORDS)
        .ok_or(ValStateError::Malformed("set runs past the end"))?;
    let (entries, after) = tail.split_at(len * ENTRY_WORDS);
    *rest = after;
    let entries = entries
        .as_chunks::<ENTRY_WORDS>()
        .0
        .iter()
        .map(|[prefix, x, power, priority]| {
            let mut key = [0u8; 33];
            key[0] = prefix[31];
            key[1..].copy_from_slice(x);
            let key = ConsensusKey::from_slice(&key)
                .map_err(|_| ValStateError::Malformed("invalid consensus key"))?;
            let power = i64::from_be_bytes(low_bytes(power));
            if power <= 0 {
                return Err(ValStateError::Malformed("voting power is not a positive int64"));
            }
            Ok(ValEntry { key, power, priority: i64::from_be_bytes(low_bytes(priority)) })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let mut addresses: Vec<Address> = entries.iter().map(|e| e.key.address()).collect();
    let in_order = entries
        .windows(2)
        .zip(addresses.windows(2))
        .all(|(e, a)| e[0].power > e[1].power || (e[0].power == e[1].power && a[0] < a[1]));
    if !in_order {
        return Err(ValStateError::Malformed("set is not in CometBFT order"));
    }
    addresses.sort_unstable();
    if addresses.windows(2).any(|a| a[0] == a[1]) {
        return Err(ValStateError::Malformed("repeated validator"));
    }
    let proposer = usize::try_from(proposer)
        .ok()
        .filter(|&p| p < entries.len())
        .ok_or(ValStateError::Malformed("proposer index outside the set"))?;
    Ok(ValSet { entries, proposer })
}

/// An `int64` ABI word: `value` sign-extended to 32 bytes, big-endian.
fn int64_word(value: i64) -> B256 {
    let mut out = [if value < 0 { 0xff } else { 0 }; 32];
    out[24..].copy_from_slice(&value.to_be_bytes());
    B256::new(out)
}

/// The low eight bytes of an ABI word.
fn low_bytes(word: &[u8; 32]) -> [u8; 8] {
    *word.last_chunk().expect("a word has 32 bytes")
}

/// The low eight bytes of an ABI word as an unsigned integer.
fn low_u64(word: &[u8; 32]) -> u64 {
    u64::from_be_bytes(low_bytes(word))
}

/// Go's `Validator`; its address orders sets and breaks priority ties.
#[derive(Clone, Copy, Debug)]
struct Validator {
    /// `Address`.
    address: Address,
    /// `PubKey`.
    key: ConsensusKey,
    /// `VotingPower`.
    power: i64,
    /// `ProposerPriority`.
    priority: i64,
}

impl Validator {
    /// `NewValidator(key, power)`, with priority 0.
    fn new(key: ConsensusKey, power: i64) -> Self {
        Self { address: key.address(), key, power, priority: 0 }
    }
}

/// Go's `ValidatorSet`; the caller keeps the stored proposer as an index.
#[derive(Clone, Debug, Default)]
struct ValidatorSet {
    /// `Validators`.
    validators: Vec<Validator>,
}

impl ValidatorSet {
    /// The working copy of `set` (`Copy()`).
    fn from_val_set(set: &ValSet) -> Self {
        Self {
            validators: set
                .entries
                .iter()
                .map(|e| Validator {
                    address: e.key.address(),
                    key: e.key,
                    power: e.power,
                    priority: e.priority,
                })
                .collect(),
        }
    }

    /// The set with `proposer` as its stored proposer index.
    fn into_val_set(self, proposer: usize) -> ValSet {
        ValSet {
            entries: self
                .validators
                .into_iter()
                .map(|v| ValEntry { key: v.key, power: v.power, priority: v.priority })
                .collect(),
            proposer,
        }
    }

    /// `TotalVotingPower()`: the clipped sum of the powers.
    fn total_voting_power(&self) -> i64 {
        self.validators.iter().fold(0, |sum, v| safe_add_clip(sum, v.power))
    }

    /// `GetByAddressMut`: the validator with `address`.
    fn get_by_address(&self, address: Address) -> Option<&Validator> {
        self.validators.iter().find(|v| v.address == address)
    }

    /// `IncrementProposerPriority(1)`; returns the proposer's index. The set must not be empty.
    fn increment_proposer_priority(&mut self) -> usize {
        let diff_max = PRIORITY_WINDOW_SIZE_FACTOR.wrapping_mul(self.total_voting_power());
        self.rescale_priorities(diff_max);
        self.shift_by_avg_proposer_priority();
        self.increment_once()
    }

    /// `RescalePriorities`.
    fn rescale_priorities(&mut self, diff_max: i64) {
        if diff_max <= 0 {
            return;
        }
        let diff = self.compute_max_min_priority_diff();
        // Go's `(diff + diffMax - 1) / diffMax`, int64 wrapping; diff_max > 0.
        let ratio = diff.wrapping_add(diff_max).wrapping_sub(1) / diff_max;
        if diff > diff_max {
            // diff > diff_max > 0 makes ratio nonzero (at least 1, or negative after a wrap).
            for v in &mut self.validators {
                v.priority = v.priority.wrapping_div(ratio);
            }
        }
    }

    /// The unexported `incrementProposerPriority`; returns the proposer's index.
    fn increment_once(&mut self) -> usize {
        for v in &mut self.validators {
            v.priority = safe_add_clip(v.priority, v.power);
        }
        let most = self.get_val_with_most_priority();
        let total = self.total_voting_power();
        let proposer = &mut self.validators[most];
        proposer.priority = safe_sub_clip(proposer.priority, total);
        most
    }

    /// `computeAvgProposerPriority`; Go's `big.Int.Div` is Euclidean.
    fn compute_avg_proposer_priority(&self) -> i64 {
        let n = self.validators.len() as i128;
        let sum: i128 = self.validators.iter().map(|v| i128::from(v.priority)).sum();
        // The floor of a mean of int64 values lies between their minimum and maximum.
        sum.div_euclid(n) as i64
    }

    /// `computeMaxMinPriorityDiff`, with int64 wrapping.
    fn compute_max_min_priority_diff(&self) -> i64 {
        let max = self.validators.iter().map(|v| v.priority).max().unwrap_or(i64::MIN);
        let min = self.validators.iter().map(|v| v.priority).min().unwrap_or(i64::MAX);
        let diff = max.wrapping_sub(min);
        if diff < 0 { diff.wrapping_neg() } else { diff }
    }

    /// `getValWithMostPriority`: ties go to the smaller address.
    fn get_val_with_most_priority(&self) -> usize {
        let mut most = 0;
        for (i, v) in self.validators.iter().enumerate().skip(1) {
            let best = &self.validators[most];
            if v.priority > best.priority ||
                (v.priority == best.priority && v.address < best.address)
            {
                most = i;
            }
        }
        most
    }

    /// `shiftByAvgProposerPriority`: subtracts the average priority from each, clipping.
    fn shift_by_avg_proposer_priority(&mut self) {
        let avg = self.compute_avg_proposer_priority();
        for v in &mut self.validators {
            v.priority = safe_sub_clip(v.priority, avg);
        }
    }

    /// `updateWithChangeSet`; on an error the set is unchanged. `allow_deletes` is false for
    /// `NewValidatorSet`, which refuses zero powers.
    fn update_with_change_set(
        &mut self,
        changes: &[(ConsensusKey, u64)],
        allow_deletes: bool,
    ) -> Result<(), ValStateError> {
        if changes.is_empty() {
            return Ok(());
        }
        let (mut updates, deletes) = process_changes(changes)?;
        if let Some(zero) = deletes.first().filter(|_| !allow_deletes) {
            return Err(ValStateError::ZeroGenesisPower { key: zero.key });
        }
        if num_new_validators(&updates, self) == 0 && self.validators.len() == deletes.len() {
            return Err(ValStateError::EmptySet);
        }
        let removed_power = verify_removals(&deletes, self)?;
        let tvp_after_updates_before_removals = verify_updates(&updates, self, removed_power)?;
        compute_new_priorities(&mut updates, self, tvp_after_updates_before_removals);
        self.apply_updates(&updates);
        self.apply_removals(&deletes);
        // Go's updateTotalVotingPower cannot fail here: verify_updates bounded the total.
        let diff_max = PRIORITY_WINDOW_SIZE_FACTOR.wrapping_mul(self.total_voting_power());
        self.rescale_priorities(diff_max);
        self.shift_by_avg_proposer_priority();
        self.validators.sort_by(|a, b| b.power.cmp(&a.power).then(a.address.cmp(&b.address)));
        Ok(())
    }

    /// `applyUpdates`: merges address-sorted `updates` into the set, sorted by address.
    fn apply_updates(&mut self, updates: &[Validator]) {
        let mut existing = core::mem::take(&mut self.validators);
        existing.sort_by_key(|v| v.address);
        let mut merged = Vec::with_capacity(existing.len() + updates.len());
        let (mut i, mut j) = (0, 0);
        while i < existing.len() && j < updates.len() {
            if existing[i].address < updates[j].address {
                merged.push(existing[i]);
                i += 1;
            } else {
                if existing[i].address == updates[j].address {
                    i += 1;
                }
                merged.push(updates[j]);
                j += 1;
            }
        }
        merged.extend_from_slice(&existing[i..]);
        merged.extend_from_slice(&updates[j..]);
        self.validators = merged;
    }

    /// `applyRemovals`: both the set and `deletes` are sorted by address.
    fn apply_removals(&mut self, deletes: &[Validator]) {
        let mut next = 0;
        self.validators.retain(|v| {
            let removed = deletes.get(next).is_some_and(|d| d.address == v.address);
            next += usize::from(removed);
            !removed
        });
    }
}

/// `safeAddClip`: `a + b`, clipped to the int64 range.
fn safe_add_clip(a: i64, b: i64) -> i64 {
    a.saturating_add(b)
}

/// `safeSubClip`: `a - b`, clipped to the int64 range.
fn safe_sub_clip(a: i64, b: i64) -> i64 {
    a.saturating_sub(b)
}

/// `processChanges`: splits valid changes into updates and zero-power removals. A `u64` power
/// reaches CometBFT as int64, so 2^63 and above are negative. Go's unstable sort may report a
/// different error for a set with several faults; both reject it.
fn process_changes(
    changes: &[(ConsensusKey, u64)],
) -> Result<(Vec<Validator>, Vec<Validator>), ValStateError> {
    let mut changes: Vec<Validator> =
        changes.iter().map(|&(key, power)| Validator::new(key, power as i64)).collect();
    changes.sort_by_key(|v| v.address);
    let mut updates = Vec::with_capacity(changes.len());
    let mut removals = Vec::with_capacity(changes.len());
    let mut prev: Option<Address> = None;
    for change in changes {
        if prev == Some(change.address) {
            return Err(ValStateError::Duplicate { key: change.key });
        }
        match change.power {
            power if power < 0 => {
                return Err(ValStateError::NegativePower { key: change.key, power });
            }
            power if power > MAX_TOTAL_VOTING_POWER => {
                return Err(ValStateError::PowerOverflow { key: change.key, power });
            }
            0 => removals.push(change),
            _ => updates.push(change),
        }
        prev = Some(change.address);
    }
    Ok((updates, removals))
}

/// `verifyUpdates`. Returns the total after the updates but before the removals, which prices
/// new members.
fn verify_updates(
    updates: &[Validator],
    vals: &ValidatorSet,
    removed_power: i64,
) -> Result<i64, ValStateError> {
    let mut deltas: Vec<i64> = updates
        .iter()
        .map(|u| match vals.get_by_address(u.address) {
            Some(v) => u.power.wrapping_sub(v.power),
            None => u.power,
        })
        .collect();
    deltas.sort_unstable();
    let mut tvp_after_removals = vals.total_voting_power().wrapping_sub(removed_power);
    for delta in deltas {
        tvp_after_removals = tvp_after_removals.wrapping_add(delta);
        if tvp_after_removals > MAX_TOTAL_VOTING_POWER {
            return Err(ValStateError::TotalOverflow);
        }
    }
    Ok(tvp_after_removals.wrapping_add(removed_power))
}

/// `numNewValidators`: how many updates name validators outside `vals`.
fn num_new_validators(updates: &[Validator], vals: &ValidatorSet) -> usize {
    updates.iter().filter(|u| vals.get_by_address(u.address).is_none()).count()
}

/// `computeNewPriorities`: a new member starts at `-(P + (P >> 3))`; others keep theirs.
fn compute_new_priorities(updates: &mut [Validator], vals: &ValidatorSet, updated_total: i64) {
    for update in updates {
        update.priority = match vals.get_by_address(update.address) {
            Some(existing) => existing.priority,
            None => updated_total.wrapping_add(updated_total >> 3).wrapping_neg(),
        };
    }
}

/// `verifyRemovals`: every removal names a validator of `vals`. Returns their total power.
fn verify_removals(deletes: &[Validator], vals: &ValidatorSet) -> Result<i64, ValStateError> {
    let mut removed_power: i64 = 0;
    for delete in deletes {
        let existing = vals
            .get_by_address(delete.address)
            .ok_or(ValStateError::UnknownRemoval { key: delete.key })?;
        removed_power = removed_power.wrapping_add(existing.power);
    }
    Ok(removed_power)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::hex;
    use serde::Deserialize;

    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    pub(super) struct Vectors {
        source: String,
        /// The fixture keys of seeds 1..256 (stock `GenPrivKeySecp256k1Eth`), so index i is
        /// seed i + 1.
        pub(super) keys: Vec<ConsensusKey>,
        cases: Vec<Case>,
    }

    impl Vectors {
        /// The case called `name`.
        pub(super) fn case(&self, name: &str) -> &Case {
            self.cases.iter().find(|case| case.name == name).unwrap()
        }
    }

    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    pub(super) struct Case {
        name: String,
        pub(super) steps: Vec<Step>,
        rpc_rebuild: Option<RpcRebuild>,
        /// Stock `ValidatorSet.Hash()` of the genesis set, for a case without updates.
        pub(super) validators_hash: Option<B256>,
    }

    /// The state after one height, or the stock Go error its updates raise. `updates` holds
    /// comma-separated `key:power` items and each set comma-separated `key:power:priority`
    /// items in set order, `key` indexing [`Vectors::keys`].
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    pub(super) struct Step {
        updates: String,
        height: Option<u64>,
        current: Option<String>,
        current_proposer: Option<usize>,
        next: Option<String>,
        next_proposer: Option<usize>,
        error: Option<String>,
    }

    /// What `LoadValidators` returns for the live `next` at `step`.
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct RpcRebuild {
        seed: u64,
        change_step: usize,
        step: usize,
        blocks: usize,
        bulk_priorities: String,
        bulk_proposer: usize,
    }

    pub(super) fn vectors() -> Vectors {
        serde_json::from_str(include_str!("../testdata/cometbft-v0.40-valstate/vectors.json"))
            .unwrap()
    }

    /// The `N` colon-separated integers of each comma-separated item of `list`.
    fn items<const N: usize>(list: &str) -> Vec<[i64; N]> {
        if list.is_empty() {
            return Vec::new();
        }
        list.split(',')
            .map(|item| {
                let fields: Vec<i64> = item.split(':').map(|f| f.parse().unwrap()).collect();
                fields.try_into().unwrap()
            })
            .collect()
    }

    /// Go's int64 powers reach the `u64` API as the same 64 bits (`negative_power` holds -1).
    pub(super) fn updates(keys: &[ConsensusKey], step: &Step) -> Vec<(ConsensusKey, u64)> {
        items(&step.updates)
            .into_iter()
            .map(|[k, power]| (keys[k as usize], power as u64))
            .collect()
    }

    fn set(keys: &[ConsensusKey], entries: &str, proposer: usize) -> ValSet {
        ValSet {
            entries: items(entries)
                .into_iter()
                .map(|[k, power, priority]| ValEntry { key: keys[k as usize], power, priority })
                .collect(),
            proposer,
        }
    }

    pub(super) fn expected(keys: &[ConsensusKey], step: &Step) -> ValState {
        ValState {
            height: step.height.unwrap(),
            current: set(keys, step.current.as_ref().unwrap(), step.current_proposer.unwrap()),
            next: set(keys, step.next.as_ref().unwrap(), step.next_proposer.unwrap()),
        }
    }

    /// Genesis from the first step, then one `advance` per later step, stopping at an error.
    fn replay(keys: &[ConsensusKey], case: &Case) -> Vec<Result<ValState, ValStateError>> {
        let mut out: Vec<Result<ValState, ValStateError>> = Vec::new();
        for step in &case.steps {
            let updates = updates(keys, step);
            let result = match out.last() {
                None => ValState::genesis(step.height.unwrap_or_default(), &updates),
                Some(Ok(state)) => state.advance(&updates),
                Some(Err(_)) => break,
            };
            out.push(result);
        }
        out
    }

    /// Whether `err` is the variant of the stock Go error `go`, naming the same validator.
    fn matches_go_error(err: &ValStateError, go: &str) -> bool {
        let names = |key: &ConsensusKey| go.contains(&hex::encode_upper(key.address()));
        match err {
            ValStateError::Duplicate { key } => go.starts_with("duplicate entry") && names(key),
            ValStateError::NegativePower { power, .. } => {
                go == format!("voting power can't be negative: {power}")
            }
            ValStateError::PowerOverflow { power, .. } => {
                go.starts_with("to prevent clipping/overflow") && go.ends_with(&format!(" {power}"))
            }
            ValStateError::UnknownRemoval { key } => {
                go.starts_with("failed to find validator") && names(key)
            }
            ValStateError::EmptySet => {
                go == "applying the validator changes would result in empty set"
            }
            ValStateError::TotalOverflow => {
                go.starts_with("total voting power of resulting valset exceeds max")
            }
            ValStateError::ZeroGenesisPower { key } => {
                go.starts_with(
                    "Cannot create validator set: cannot process validators with voting power 0",
                ) && names(key)
            }
            ValStateError::Malformed(_) => false,
        }
    }

    #[test]
    fn every_go_vector_step_replays_exactly() {
        let vectors = vectors();
        assert!(vectors.source.starts_with("github.com/cometbft/cometbft v0.40.1 "));
        let mut names: Vec<&str> = vectors.cases.iter().map(|c| c.name.as_str()).collect();
        names.sort_unstable();
        let mut want = vec![
            "genesis_1",
            "genesis_4",
            "genesis_120",
            "added_member_ends_lowest",
            "stored_proposer_removed",
            "power_only_change",
            "same_power_update",
            "rescale_trigger",
            "priority_ties",
            "near_max_total",
            "full_replacement",
            "per_block_diff_ten_heights",
            "replace_128_with_128_other_keys",
            "fallback_key_reweighted_as_seat_key",
            "maximum_128_members",
            "max_total_switches_with_128_fallback_keys",
            "rpc_rebuild_diverges",
            "duplicate_update",
            "remove_unknown",
            "remove_all",
            "negative_power",
            "power_overflow",
            "total_overflow",
            "genesis_zero_power",
            "random_0",
            "random_1",
            "random_2",
            "random_3",
            "random_4",
            "random_5",
            "random_6",
            "random_7",
        ];
        want.sort_unstable();
        assert_eq!(names, want);

        let mut errors = 0;
        for case in &vectors.cases {
            let replayed = replay(&vectors.keys, case);
            assert_eq!(
                replayed.len(),
                case.steps.len(),
                "{}: an error ended the replay early",
                case.name
            );
            for (i, (step, result)) in case.steps.iter().zip(replayed).enumerate() {
                match (&step.error, result) {
                    (None, Ok(state)) => {
                        assert_eq!(state, expected(&vectors.keys, step), "{} step {i}", case.name)
                    }
                    (Some(go), Err(err)) => {
                        assert!(
                            matches_go_error(&err, go),
                            "{} step {i}: {err:?} vs {go}",
                            case.name
                        );
                        errors += 1;
                    }
                    (go, result) => panic!("{} step {i}: Go {go:?}, Rust {result:?}", case.name),
                }
            }
        }
        assert_eq!(errors, 7);
    }

    #[test]
    fn rpc_rebuild_is_not_the_live_state() {
        let vectors = vectors();
        let case = vectors.case("rpc_rebuild_diverges");
        let rpc = case.rpc_rebuild.as_ref().unwrap();
        assert_eq!(rpc.step, rpc.change_step + rpc.blocks);
        assert!(!case.steps[rpc.change_step].updates.is_empty());
        assert!(case.steps[rpc.change_step + 1..=rpc.step].iter().all(|s| s.updates.is_empty()));

        let live = replay(&vectors.keys, case).swap_remove(rpc.step).unwrap();
        assert_eq!(live, expected(&vectors.keys, &case.steps[rpc.step]));
        let live_priorities: Vec<i64> = live.next.entries.iter().map(|e| e.priority).collect();
        let bulk: Vec<i64> = rpc.bulk_priorities.split(',').map(|p| p.parse().unwrap()).collect();
        assert_eq!(bulk.len(), live_priorities.len());
        assert_ne!(bulk, live_priorities, "seed {}: the rebuild matches the live state", rpc.seed);
        assert!(rpc.bulk_proposer < bulk.len());
    }

    /// Stock CometBFT reached the recorded states from `committee::validator_updates`' own list.
    #[test]
    fn per_block_cases_record_the_decider_updates() {
        let vectors = vectors();
        let keys = &vectors.keys;
        let switch = |name: &str| {
            let steps = &vectors.case(name).steps[1..];
            updates(keys, steps.iter().find(|step| !step.updates.is_empty()).unwrap())
        };
        for name in [
            "per_block_diff_ten_heights",
            "replace_128_with_128_other_keys",
            "fallback_key_reweighted_as_seat_key",
            "max_total_switches_with_128_fallback_keys",
        ] {
            for (index, pair) in vectors.case(name).steps.windows(2).enumerate() {
                let (before, after) = (expected(keys, &pair[0]), expected(keys, &pair[1]));
                assert_eq!(
                    crate::committee::validator_updates(
                        &before.next.members(),
                        &after.next.members()
                    ),
                    updates(keys, &pair[1]),
                    "{name} at step {}",
                    index + 1
                );
            }
        }
        let reweighted = switch("fallback_key_reweighted_as_seat_key");
        assert_eq!(reweighted.len(), 4);
        assert!(reweighted.contains(&(keys[0], 250_000)));
        assert!(reweighted.iter().all(|&(key, power)| key == keys[0] || power == 0));
        let replaced = switch("replace_128_with_128_other_keys");
        assert_eq!(replaced.len(), 256);
        assert_eq!(replaced.iter().filter(|(_, power)| *power == 0).count(), 128);
    }

    /// Stock CometBFT checks the total only after removals, so a switch may pass through
    /// `MAX_TOTAL_POWER + 128` before them.
    #[test]
    fn max_total_switches_exceed_the_maximum_only_before_removals() {
        let vectors = vectors();
        let keys = &vectors.keys;
        let case = vectors.case("max_total_switches_with_128_fallback_keys");
        assert!(case.steps.iter().all(|step| step.error.is_none()));
        let total = |set: &[(ConsensusKey, u64)]| -> i128 {
            set.iter().map(|(_, power)| i128::from(*power)).sum()
        };
        let max = i128::from(crate::committee::MAX_TOTAL_POWER);
        let members = crate::params::MAX_SET_MEMBERS;
        let mut switches = Vec::new();
        let mut shared_power = 0;
        for pair in case.steps.windows(2) {
            let changes = updates(keys, &pair[1]);
            if changes.is_empty() {
                continue;
            }
            let (before, after) =
                (expected(keys, &pair[0]).next.members(), expected(keys, &pair[1]).next.members());
            let old: std::collections::BTreeMap<_, _> = before.iter().copied().collect();
            let added: i128 = changes
                .iter()
                .filter(|(_, power)| *power > 0)
                .map(|(key, power)| i128::from(*power) - old.get(key).map_or(0, |&p| i128::from(p)))
                .sum();
            let removed = changes.iter().filter(|(_, power)| *power == 0).count();
            switches.push((total(&before) + added, removed, after.len(), total(&after)));
            // Seed 129, the shared fallback key, at its seat power.
            if let Some(&(_, power)) =
                after.iter().find(|&&(key, power)| key == keys[128] && power > 1)
            {
                shared_power = i128::from(power);
            }
        }
        assert!(shared_power > 1);
        assert_eq!(
            switches,
            [
                (max + 128, 128, members, max),
                (max + 128, 128, members, 128),
                (max + 127, 127, members, max),
                (max - shared_power + 128, 127, members, 128),
            ]
        );
    }

    #[test]
    fn comet_order_matches_stock_set_order() {
        let vectors = vectors();
        let genesis = &vectors.case("maximum_128_members").steps[0];
        let stock: Vec<ValEntry> = expected(&vectors.keys, genesis)
            .current
            .entries
            .into_iter()
            .map(|entry| ValEntry { priority: 0, ..entry })
            .collect();
        let mut members = updates(&vectors.keys, genesis);
        assert_eq!(members.len(), 128);
        assert_ne!(members, ValSet { entries: stock.clone(), proposer: 0 }.members());
        assert_eq!(comet_order(&members), Ok(stock.clone()));
        members.reverse();
        assert_eq!(comet_order(&members), Ok(stock));
        let [key, other] = [vectors.keys[0], vectors.keys[1]];
        assert_eq!(
            comet_order(&[(key, 1), (other, 3), (key, 2)]),
            Err(ValStateError::Duplicate { key })
        );
    }

    /// A known appHash vector.
    #[test]
    fn app_hash_is_three_words() {
        let block_hash = B256::repeat_byte(0x11);
        let val_state_hash = alloy_primitives::b256!(
            "368f341ba9eb8b6d6cadbd5b944daed7ed417b273d1257911a7fd18320f2a81b"
        );
        let app_tag = hex!("45544e415f4150505f484153485f563100000000000000000000000000000000");
        let preimage = [&app_tag[..], block_hash.as_slice(), val_state_hash.as_slice()].concat();
        assert_eq!(preimage.len(), 96);
        assert_eq!(app_hash(block_hash, val_state_hash), keccak256(&preimage));
        assert_eq!(
            app_hash(block_hash, val_state_hash),
            alloy_primitives::b256!(
                "381ceb5a317bd34b0b19b9972191a994c384b4873a3694cfd46cb155c7d8b451"
            )
        );
        assert_ne!(app_hash(val_state_hash, block_hash), app_hash(block_hash, val_state_hash));
    }

    fn priorities(set: &ValSet) -> Vec<i64> {
        set.entries.iter().map(|e| e.priority).collect()
    }

    /// Stepping one height at a time rescales; a two-step stock rebuild rescales only once.
    #[test]
    fn per_height_increments_rescale_where_the_stock_rebuild_does_not() {
        let x = spec_5c_state(100);
        let once = x.advance(&[]).unwrap();
        assert_eq!(priorities(&once.next), [7, 4, 100, -109]); // spread 209 > 2·100
        assert_eq!(once.next.proposer, 1); // B
        let twice = once.advance(&[]).unwrap();
        assert_eq!(twice.height, 102);
        assert_eq!(priorities(&twice.next), [36, 35, -17, -53]);
        assert_eq!(twice.next.proposer, 2); // C
        let bulk = stock_lookup(&x.next, 2);
        assert_eq!(priorities(&bulk), [40, 37, 33, -108]);
        assert_eq!(bulk.proposer, 2); // C
        assert_ne!(bulk, twice.next);
    }

    #[test]
    fn entries_are_in_comet_order() {
        let vectors = vectors();
        for case in &vectors.cases {
            for state in replay(&vectors.keys, case).into_iter().flatten() {
                for set in [&state.current, &state.next] {
                    assert!(set.proposer < set.entries.len(), "{}", case.name);
                    for pair in set.entries.windows(2) {
                        let (a, b) = (&pair[0], &pair[1]);
                        assert!(
                            a.power > b.power ||
                                (a.power == b.power && a.key.address() < b.key.address()),
                            "{}: {a:?} before {b:?}",
                            case.name
                        );
                    }
                }
            }
        }
    }

    /// The encoding example's state: two members whose keys have x = 1 and x = 2.
    fn example_state() -> ValState {
        let key = |prefix: u8, x: u8| {
            let mut bytes = [0; 33];
            bytes[0] = prefix;
            bytes[32] = x;
            ConsensusKey::from_slice(&bytes).unwrap()
        };
        let set = |priorities: [i64; 2], proposer| ValSet {
            entries: vec![
                ValEntry { key: key(2, 1), power: 10, priority: priorities[0] },
                ValEntry { key: key(3, 2), power: 10, priority: priorities[1] },
            ],
            proposer,
        };
        ValState { height: 6, current: set([-5, 5], 1), next: set([5, -5], 0) }
    }

    // The first hash is the example's; `cast` computed the other two from the same encoding
    // with the proposers changed.
    #[test]
    fn hash_matches_the_enc_a_29a_example() {
        use alloy_primitives::b256;
        let mut state = example_state();
        let preimage = state.encode();
        assert_eq!(preimage.len(), 768);
        assert_eq!(ValState::decode(&preimage), Ok(state.clone()));
        assert_eq!(
            state.hash(),
            b256!("368f341ba9eb8b6d6cadbd5b944daed7ed417b273d1257911a7fd18320f2a81b")
        );
        state.current.proposer = 0;
        state.next.proposer = 0;
        assert_eq!(
            state.hash(),
            b256!("588b4676269a2f51fc3310c20ad915828ec9ae5bb9f3099c4be43054b6429e1b")
        );
        state.current.proposer = 1;
        state.next.proposer = 1;
        assert_eq!(
            state.hash(),
            b256!("2c7893e7eadea5b4bb0d1bbf7e70f38db98775a52a5a6b46e809e25181bb387e")
        );
    }

    #[test]
    fn encode_decode_round_trips_every_go_vector_state() {
        let vectors = vectors();
        let mut states = 0;
        for case in &vectors.cases {
            for state in replay(&vectors.keys, case).into_iter().flatten() {
                let bytes = state.encode();
                let entries = state.current.entries.len() + state.next.entries.len();
                assert_eq!(bytes.len(), 32 * (8 + 4 * entries), "{}", case.name);
                assert_eq!(ValState::decode(&bytes), Ok(state.clone()), "{}", case.name);
                assert_eq!(state.hash(), keccak256(&bytes), "{}", case.name);
                states += 1;
            }
        }
        assert!(states > 100, "only {states} states");
    }

    #[test]
    fn decode_rejects_non_canonical_bytes() {
        let state = example_state();
        let k1 = state.current.entries[0].key;
        let bytes = state.encode();
        // Words: head 0..6, current length 6, current entry i at 7 + 4i..11 + 4i.
        let with_word = |index: usize, value: B256| {
            let mut out = bytes.clone();
            out[32 * index..32 * (index + 1)].copy_from_slice(value.as_slice());
            out
        };
        let with_state = |edit: &dyn Fn(&mut ValState)| {
            let mut edited = state.clone();
            edit(&mut edited);
            edited.encode()
        };
        let mut trailing_byte = bytes.clone();
        trailing_byte.push(0);
        let trailing_word = [&bytes[..], &[0; 32]].concat();
        let mut height_above_u64 = word(state.height);
        height_above_u64.0[23] = 1;
        let cases = [
            ("wrong tag", with_word(0, tag(b"ETNA_VAL_STATE_V2"))),
            ("height above u64", with_word(1, height_above_u64)),
            ("wrong current offset", with_word(2, word(0xe0))),
            ("wrong next offset", with_word(4, word(0x1e0 + 32))),
            ("trailing byte", trailing_byte),
            ("trailing word", trailing_word),
            ("truncated", bytes[..bytes.len() - 32].to_vec()),
            ("huge length", with_word(6, B256::repeat_byte(0xff))),
            ("unsorted pair", with_state(&|s| s.current.entries.swap(0, 1))),
            (
                "duplicate key",
                with_state(&|s| s.current.entries[1] = ValEntry { key: k1, power: 9, priority: 0 }),
            ),
            ("prefix byte 4", with_word(7, word(4))),
            ("power 0", with_state(&|s| s.current.entries[1].power = 0)),
            ("power above int64", with_word(9, word(u64::MAX))),
            ("current proposer index = len", with_state(&|s| s.current.proposer = 2)),
            ("next proposer index = len", with_state(&|s| s.next.proposer = 2)),
            // current[0]'s priority -5 zero-extended, as a uint64 would be written.
            ("priority not sign-extended", with_word(10, word((-5i64) as u64))),
        ];
        for (name, bytes) in cases {
            assert!(
                matches!(ValState::decode(&bytes), Err(ValStateError::Malformed(_))),
                "{name}: {:?}",
                ValState::decode(&bytes)
            );
        }
    }

    #[test]
    fn clipping_helpers_saturate_like_go() {
        assert_eq!(safe_add_clip(i64::MAX, 1), i64::MAX);
        assert_eq!(safe_add_clip(i64::MAX - 1, 1), i64::MAX);
        assert_eq!(safe_add_clip(1, i64::MAX), i64::MAX);
        assert_eq!(safe_add_clip(i64::MIN, -1), i64::MIN);
        assert_eq!(safe_add_clip(i64::MIN + 1, -1), i64::MIN);
        assert_eq!(safe_add_clip(i64::MIN, i64::MIN), i64::MIN);
        assert_eq!(safe_add_clip(i64::MAX, i64::MIN), -1);
        assert_eq!(safe_sub_clip(i64::MIN, 1), i64::MIN);
        assert_eq!(safe_sub_clip(i64::MIN + 1, 1), i64::MIN);
        assert_eq!(safe_sub_clip(i64::MIN, i64::MAX), i64::MIN);
        assert_eq!(safe_sub_clip(i64::MAX, -1), i64::MAX);
        assert_eq!(safe_sub_clip(0, i64::MIN), i64::MAX);
        assert_eq!(safe_sub_clip(-1, i64::MIN), i64::MAX);
        assert_eq!(safe_sub_clip(i64::MIN, i64::MIN), 0);
    }
}

/// Proposer-priority vectors from stock CometBFT v0.40.1.
#[cfg(test)]
mod priority_vector_tests {
    use super::*;
    use crate::test_utils::test_key;

    /// Three fixture keys in address order: A < B < C.
    fn ordered_keys() -> [ConsensusKey; 3] {
        let mut keys = [test_key(1), test_key(2), test_key(3)];
        keys.sort_by_key(|key| key.address());
        keys
    }

    /// A state whose next set is `entries`, already in CometBFT order.
    fn state(entries: Vec<ValEntry>) -> ValState {
        let set = ValSet { entries, proposer: 0 };
        ValState { height: 5, current: set.clone(), next: set }
    }

    /// `(key, priority)` of each member of `set`, and the stored proposer's key.
    fn priorities(set: &ValSet) -> (Vec<(ConsensusKey, i64)>, ConsensusKey) {
        (
            set.entries.iter().map(|entry| (entry.key, entry.priority)).collect(),
            set.entries[set.proposer].key,
        )
    }

    /// One increment rescales priorities toward zero and recentres them.
    #[test]
    fn one_increment_rescales_toward_zero_and_always_centres() {
        let [a, b, _] = ordered_keys();
        for (start, end) in [((-3, 2), (0, 0)), ((-1, 0), (1, 0))] {
            let s = state(vec![
                ValEntry { key: a, power: 1, priority: start.0 },
                ValEntry { key: b, power: 1, priority: start.1 },
            ]);
            let next = s.advance(&[]).unwrap().next;
            assert_eq!(priorities(&next), (vec![(a, end.0), (b, end.1)], b), "{start:?}");
        }
    }

    /// C starts at −(17 + 17 >> 3) = −19, priced by the total before B's removal.
    #[test]
    fn a_new_member_starts_below_the_power_before_removals() {
        let [a, b, c] = ordered_keys();
        let s = state(vec![
            ValEntry { key: a, power: 5, priority: 0 },
            ValEntry { key: b, power: 4, priority: 0 },
        ]);
        let next = s.advance(&[(b, 0), (c, 8)]).unwrap().next;
        assert_eq!(priorities(&next), (vec![(c, -1), (a, 2)], a));
    }
}
