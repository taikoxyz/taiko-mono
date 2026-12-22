//! Completed authenticated proposal reads retained across cancelled rounds.
use super::{App, Rejection};
use crate::{
    engine::Engine,
    envelope::AnchorWitness,
    fallback::{FallbackKeys, fetch_fallback_keys},
    l1::{L1Source, ReadBounded},
    store::AppState,
    types::AnchorState,
};
use alloy_primitives::{Address, B256, U256};
use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, MutexGuard, PoisonError},
};

/// Proposer-independent authenticated reads for the pending height.
#[derive(Debug, Default)]
pub(super) struct PreparationCache {
    /// Key-to-seat words by parent hash and address; immutable at a fixed block hash.
    pub(super) seat_words: BTreeMap<(B256, Address), U256>,
    /// Anchor proof and the anchor it proves; reuse requires a freshly matching header hash.
    pub(super) anchor: Option<(AnchorWitness, AnchorState)>,
    /// Number and L1 timestamp of the last own finalized header read.
    pub(super) finalized_time: Option<(u64, u64)>,
    /// Fallback key lists the height's proposals fetched, by hash; `Commit` drops them.
    fallback_keys: HashMap<B256, FallbackKeys>,
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Locks the cache without holding its guard across I/O.
    pub(super) fn preparation_cache(&self) -> MutexGuard<'_, PreparationCache> {
        self.preparation_cache.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Clears the cache after commit.
    pub(super) fn prepare_next_height(&self) {
        *self.preparation_cache() = PreparationCache::default();
    }

    /// Makes sure this node holds the fallback key list `anchor` proves before a block on it is
    /// decided, fetching it from the own L1 for `FinalizeBlock`.
    ///
    /// Unavailability is [`Rejection::FallbackKeysUnavailable`]: a liveness pause, never a
    /// verdict on the block.
    pub(super) async fn prefetch_fallback_keys(
        &self,
        state: &AppState,
        anchor: &AnchorState,
    ) -> Result<(), Rejection> {
        let hash = anchor.inbox.fallback_keys_hash;
        if state.fallback_keys.contains_key(&hash) || self.prefetched_fallback_keys(hash).is_some()
        {
            return Ok(());
        }
        let l1 = ReadBounded { l1: Arc::clone(&self.l1), limit: self.opts.list_read_timeout() };
        let keys = fetch_fallback_keys(&l1, self.params.inbox, hash, anchor.hash, anchor.number, 0)
            .await
            .map_err(|error| {
                tracing::warn!(%hash, %error, "the own L1 gives no fallback key list yet");
                Rejection::FallbackKeysUnavailable(hash)
            })?;
        self.preparation_cache().fallback_keys.insert(hash, keys);
        Ok(())
    }

    /// The fallback key list with hash `hash` a proposal of this height fetched, if any.
    pub(super) fn prefetched_fallback_keys(&self, hash: B256) -> Option<FallbackKeys> {
        self.preparation_cache().fallback_keys.get(&hash).cloned()
    }
}
