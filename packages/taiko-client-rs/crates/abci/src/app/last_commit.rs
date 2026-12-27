//! The `missBitmap` a block's LastCommit gives.
//!
//! Stock CometBFT builds the LastCommit it hands over from the set that signs the committed
//! height. Seat words are read at the committed parent's hash, never the judged block's, and a
//! failed read is never a zero word.

use std::collections::BTreeMap;

use alloy_primitives::Address;
use tendermint::{
    abci::types::{BlockSignatureInfo, Validator},
    block::BlockIdFlag,
};

use super::{App, Rejection, deadline};
use crate::{
    engine::{Engine, staking::seat_words},
    l1::L1Source,
    store::AppState,
};

/// The validators of the LastCommit entries `votes` that are not `BLOCK_ID_FLAG_COMMIT`.
/// `PrepareProposal`, `ProcessProposal` and `FinalizeBlock` all read the LastCommit through it.
pub(crate) fn missing_signers<'a>(
    votes: impl IntoIterator<Item = (&'a Validator, BlockSignatureInfo)>,
) -> Vec<Address> {
    votes
        .into_iter()
        .filter(|(_, info)| *info != BlockSignatureInfo::Flag(BlockIdFlag::Commit))
        .map(|(validator, _)| Address::from(validator.address))
        .collect()
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// The `missBitmap` of the `missing` signers, from their seat words in the committed parent's
    /// post-state (cached per parent hash).
    ///
    /// A retryable read failure or timeout is [`Rejection::ElState`].
    pub(super) async fn miss_bitmap(
        &self,
        state: &AppState,
        missing: &[Address],
    ) -> Result<u128, Rejection> {
        let parent = state.parent.hash;
        let (mut words, unread) = {
            let cache = self.preparation_cache();
            let mut words = BTreeMap::new();
            let mut unread = Vec::new();
            for &address in missing {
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
        Ok(etna_core::miss::miss_bitmap(missing, |address| words[&address]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{commit_info, extended_commit_info, fallback_list};

    #[test]
    fn only_a_commit_counts_in_every_last_commit() {
        let signers = fallback_list(&[1, 2, 3]).validator_set();
        let commit =
            commit_info(&signers, &[BlockIdFlag::Commit, BlockIdFlag::Absent, BlockIdFlag::Nil]);
        let missing: Vec<_> = signers[1..].iter().map(|(key, _)| key.address()).collect();
        let votes = commit.votes.iter().map(|vote| (&vote.validator, vote.sig_info));
        assert_eq!(missing_signers(votes), missing);
        let extended = extended_commit_info(&commit);
        let votes = extended.votes.iter().map(|vote| (&vote.validator, vote.sig_info));
        assert_eq!(missing_signers(votes), missing);
        assert!(missing_signers([]).is_empty());
    }
}
