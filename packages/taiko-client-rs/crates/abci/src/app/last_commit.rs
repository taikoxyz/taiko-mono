//! A block's LastCommit, checked against the validator-state replica, and the `missBitmap` it
//! gives.
//!
//! The LastCommit must name the replica's parent signers entry by entry before flags are paired
//! by position; a disagreement is a safety halt. A state-synced replica holds no set that signs
//! its height s, so at s + 1 the decided LastCommit names it. Seat words are read at the
//! committed parent's hash, never the judged block's, and a failed read is never a zero word.

use std::collections::BTreeMap;

use alloy_primitives::Address;
use tendermint::{
    abci::types::{BlockSignatureInfo, ExtendedVoteInfo, Validator, VoteInfo},
    block::BlockIdFlag,
};

use super::{App, Rejection, deadline};
use crate::{
    engine::{Engine, staking::seat_words},
    l1::L1Source,
    store::AppState,
    valstate::ValEntry,
};

/// How a LastCommit disagrees with the replica's parent signers. Each is a safety halt:
/// CometBFT builds the list from its own stored set, so it never differs from a correct replica.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum LastCommitError {
    /// The list has another number of entries than the set has validators.
    #[error("the LastCommit lists {got} validators, the set that signs the parent has {expected}")]
    Length {
        /// The number of validators in the set that signs the parent.
        expected: usize,
        /// The number of entries in the LastCommit.
        got: usize,
    },
    /// The entry at `index` names another address than the set's validator there.
    #[error("LastCommit entry {index} names another validator than the set that signs the parent")]
    Validator {
        /// The entry's position.
        index: usize,
    },
    /// The entry at `index` gives its validator another power than the set does.
    #[error("LastCommit entry {index} gives another power than the set that signs the parent")]
    Power {
        /// The entry's position.
        index: usize,
    },
    /// The entry at `index` carries no `block_id_flag`, only a signed-or-not bit.
    #[error("LastCommit entry {index} carries no block_id_flag")]
    Flag {
        /// The entry's position.
        index: usize,
    },
}

/// Whether each of `parent_signers` voted `BLOCK_ID_FLAG_COMMIT` in `votes`.
pub(crate) fn committed_flags(
    parent_signers: &[ValEntry],
    votes: &[VoteInfo],
) -> Result<Vec<bool>, LastCommitError> {
    flags(parent_signers, votes.iter().map(|vote| (&vote.validator, vote.sig_info)))
}

/// [`committed_flags`] of `PrepareProposal`'s extended LastCommit.
pub(crate) fn extended_committed_flags(
    parent_signers: &[ValEntry],
    votes: &[ExtendedVoteInfo],
) -> Result<Vec<bool>, LastCommitError> {
    flags(parent_signers, votes.iter().map(|vote| (&vote.validator, vote.sig_info)))
}

/// The addresses of the set that signs `state`'s height, in CometBFT order, and whether each
/// voted `BLOCK_ID_FLAG_COMMIT` in the decided LastCommit `votes`.
///
/// Right after state sync at s the state holds no such set, so the votes give its addresses: stock
/// CometBFT builds them from the set its light client verified for s (DATA-5.4-3a).
pub(crate) fn decided_signers(
    state: &AppState,
    votes: &[VoteInfo],
) -> Result<(Vec<Address>, Vec<bool>), LastCommitError> {
    if !state.at_snapshot() {
        let committed = committed_flags(&state.parent_signers, votes)?;
        return Ok((addresses(&state.parent_signers), committed));
    }
    let committed = votes
        .iter()
        .enumerate()
        .map(|(index, vote)| commit_flag(index, vote.sig_info))
        .collect::<Result<_, _>>()?;
    Ok((votes.iter().map(|vote| Address::from(vote.validator.address)).collect(), committed))
}

/// The addresses of `entries`, in order.
pub(crate) fn addresses(entries: &[ValEntry]) -> Vec<Address> {
    entries.iter().map(|entry| entry.key.address()).collect()
}

/// [`committed_flags`] of `votes`, each entry's validator with its signature information.
fn flags<'a>(
    parent_signers: &[ValEntry],
    votes: impl ExactSizeIterator<Item = (&'a Validator, BlockSignatureInfo)>,
) -> Result<Vec<bool>, LastCommitError> {
    if votes.len() != parent_signers.len() {
        return Err(LastCommitError::Length { expected: parent_signers.len(), got: votes.len() });
    }
    parent_signers
        .iter()
        .zip(votes)
        .enumerate()
        .map(|(index, (entry, (validator, sig_info)))| {
            if validator.address != entry.key.address().into_array() {
                return Err(LastCommitError::Validator { index });
            }
            if u64::try_from(entry.power) != Ok(validator.power.value()) {
                return Err(LastCommitError::Power { index });
            }
            commit_flag(index, sig_info)
        })
        .collect()
}

/// Whether the entry at `index` voted `BLOCK_ID_FLAG_COMMIT`; a bare signed bit is refused.
fn commit_flag(index: usize, sig_info: BlockSignatureInfo) -> Result<bool, LastCommitError> {
    match sig_info {
        BlockSignatureInfo::Flag(flag) => Ok(flag == BlockIdFlag::Commit),
        BlockSignatureInfo::LegacySigned => Err(LastCommitError::Flag { index }),
    }
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// The `missBitmap` for the `committed` flags of `signers`, from the missing validators' seat
    /// words in the committed parent's post-state (cached per parent hash).
    ///
    /// A retryable read failure or timeout is [`Rejection::ElState`].
    pub(super) async fn miss_bitmap(
        &self,
        state: &AppState,
        signers: &[Address],
        committed: &[bool],
    ) -> Result<u128, Rejection> {
        let missing = etna_core::miss::missing_addresses(signers, committed)
            .ok_or(LastCommitError::Length { expected: signers.len(), got: committed.len() })?;
        let parent = state.parent.hash;
        let (mut words, unread) = {
            let cache = self.preparation_cache();
            let mut words = BTreeMap::new();
            let mut unread = Vec::new();
            for &address in &missing {
                match cache.seat_words.get(&(parent, address)) {
                    Some(&word) => {
                        words.insert(address, word);
                    }
                    None => unread.push(address),
                }
            }
            (words, unread)
        };
        let limit = self.opts.engine_timeout;
        let read = match deadline(
            "seat word read",
            limit,
            seat_words(self.engine(), self.params.staking, parent, &unread),
        )
        .await
        {
            Ok(read) => read,
            Err(Rejection::Engine(error)) if error.is_retryable() => {
                return Err(Rejection::ElState(format!(
                    "the key-to-seat words at the parent {parent}: {error}"
                )));
            }
            Err(Rejection::Timeout(what)) => {
                return Err(Rejection::ElState(format!(
                    "{what} at the parent {parent} timed out after {limit:?}"
                )));
            }
            Err(other) => return Err(other),
        };
        self.preparation_cache()
            .seat_words
            .extend(read.iter().map(|(&address, &word)| ((parent, address), word)));
        words.extend(read);
        // Cannot panic: `seat_words` answers every address it is given or fails.
        Ok(etna_core::miss::miss_bitmap(&missing, |address| words[&address]))
    }
}

#[cfg(test)]
mod tests {
    use tendermint::abci::types::CommitInfo;

    use super::*;
    use crate::{
        test_utils::{commit_info, extended_commit_info, fallback_list},
        valstate::comet_order,
    };

    /// A three-key set in CometBFT order.
    fn signers() -> Vec<ValEntry> {
        comet_order(&fallback_list(&[1, 2, 3]).validator_set()).unwrap()
    }

    #[test]
    fn only_a_commit_counts_and_a_bare_signed_bit_is_refused() {
        let signers = signers();
        let commit: CommitInfo =
            commit_info(&signers, &[BlockIdFlag::Commit, BlockIdFlag::Absent, BlockIdFlag::Nil]);
        let extended = extended_commit_info(&commit);
        assert_eq!(committed_flags(&signers, &commit.votes), Ok(vec![true, false, false]));
        assert_eq!(
            extended_committed_flags(&signers, &extended.votes),
            Ok(vec![true, false, false])
        );
        assert_eq!(committed_flags(&[], &[]), Ok(vec![]));

        let mut legacy = commit.clone();
        legacy.votes[2].sig_info = BlockSignatureInfo::LegacySigned;
        assert_eq!(
            committed_flags(&signers, &legacy.votes),
            Err(LastCommitError::Flag { index: 2 })
        );
        let mut legacy = extended_commit_info(&commit);
        legacy.votes[0].sig_info = BlockSignatureInfo::LegacySigned;
        assert_eq!(
            extended_committed_flags(&signers, &legacy.votes),
            Err(LastCommitError::Flag { index: 0 })
        );
    }

    /// Right after state sync at s the decided LastCommit names the set that signs s; above s the
    /// replica's own set must match it.
    #[test]
    fn at_a_snapshot_the_decided_votes_name_the_signers() {
        let (mut state, _) = crate::test_utils::Fixture::genesis(1).synced_state(12, 12);
        state.parent_signers.clear();
        let signers = signers();
        let commit =
            commit_info(&signers, &[BlockIdFlag::Commit, BlockIdFlag::Absent, BlockIdFlag::Nil]);
        let named = addresses(&signers);
        assert_eq!(decided_signers(&state, &commit.votes), Ok((named, vec![true, false, false])));
        let mut legacy = commit.clone();
        legacy.votes[1].sig_info = BlockSignatureInfo::LegacySigned;
        assert_eq!(decided_signers(&state, &legacy.votes), Err(LastCommitError::Flag { index: 1 }));

        state.execution_floor.as_mut().unwrap().number = 11;
        let error = decided_signers(&state, &commit.votes);
        assert_eq!(error, Err(LastCommitError::Length { expected: 0, got: 3 }));
    }

    /// The length is checked before any entry.
    #[test]
    fn the_first_disagreement_is_reported() {
        let signers = signers();
        let commit = commit_info(&signers, &[BlockIdFlag::Commit; 3]);
        let mut both = commit.clone();
        both.votes[1].validator.power = tendermint::vote::Power::from(5u32);
        both.votes[2].validator.address = [7; 20];
        assert_eq!(
            committed_flags(&signers, &both.votes),
            Err(LastCommitError::Power { index: 1 })
        );
        both.votes.pop();
        assert_eq!(
            committed_flags(&signers, &both.votes),
            Err(LastCommitError::Length { expected: 3, got: 2 })
        );
    }
}
