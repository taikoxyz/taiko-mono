//! Completed authenticated proposal reads retained across cancelled rounds.
use super::{App, Rejection};
use crate::{
    engine::Engine,
    envelope::AnchorWitness,
    fallback::{FallbackKeys, fetch_fallback_keys},
    l1::{L1Error, L1Source, ReadBounded},
    store::AppState,
    types::AnchorState,
};
use alloy_primitives::{Address, B256, U256};
use std::{
    collections::{BTreeMap, HashMap},
    future::Future,
    sync::{Arc, MutexGuard, PoisonError},
};
use tokio::{sync::watch, task::JoinHandle};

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
    /// One list fetch by hash, surviving cancellation and `Commit` so a deep log scan completes
    /// for a later proposal.
    fallback_flight: Option<FallbackFetch>,
}

/// One task whose result survives cancellation of its waiting round; dropping it aborts it.
#[derive(Debug)]
struct FallbackFetch {
    /// Exact context under which the result is valid.
    key: B256,
    /// Finished result, or `None` until the owned task publishes it.
    result: watch::Receiver<Option<Result<FallbackKeys, B256>>>,
    /// Owned task; never detached when its context becomes obsolete.
    task: JoinHandle<()>,
}

impl FallbackFetch {
    /// Whether the completed read failed; a later round then starts fresh.
    fn failed(&self) -> bool {
        self.result.borrow().as_ref().is_some_and(Result::is_err)
    }

    /// Starts one fetch with no overall deadline; it must bound each of its reads.
    fn spawn(
        key: B256,
        fetch: impl Future<Output = Result<FallbackKeys, B256>> + Send + 'static,
    ) -> Self {
        let (sender, result) = watch::channel(None);
        let task = tokio::spawn(async move {
            let _ = sender.send(Some(fetch.await));
        });
        Self { key, result, task }
    }

    /// The task's result, once it completed successfully.
    fn succeeded(&self) -> Option<FallbackKeys> {
        self.result.borrow().as_ref().and_then(|result| result.as_ref().ok().cloned())
    }
}

impl Drop for FallbackFetch {
    /// Cancels any read that no longer belongs to the app's current preparation context.
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// Waits for a task's verified result without holding the cache mutex across an await.
async fn wait_for_fetch(
    mut result: watch::Receiver<Option<Result<FallbackKeys, B256>>>,
) -> Result<FallbackKeys, Rejection> {
    loop {
        let completed = result.borrow().clone();
        if let Some(completed) = completed {
            return completed.map_err(Rejection::FallbackKeysUnavailable);
        }
        result.changed().await.map_err(|_| {
            Rejection::L1(L1Error::Rpc("proposal fetch task stopped without a result".into()))
        })?;
    }
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Locks the cache without holding its guard across I/O.
    pub(super) fn preparation_cache(&self) -> MutexGuard<'_, PreparationCache> {
        self.preparation_cache.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Clears the cache after commit, retaining an in-flight fallback list fetch.
    pub(super) fn prepare_next_height(&self) {
        let mut cache = self.preparation_cache();
        let fallback_flight = cache.fallback_flight.take();
        *cache = PreparationCache { fallback_flight, ..Default::default() };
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
        if state.fallback_keys.contains_key(&hash) {
            return Ok(());
        }
        let result = {
            let mut cache = self.preparation_cache();
            if cache.fallback_keys.contains_key(&hash) {
                return Ok(());
            }
            if cache
                .fallback_flight
                .as_ref()
                .is_none_or(|flight| flight.key != hash || flight.failed())
            {
                let l1 =
                    ReadBounded { l1: Arc::clone(&self.l1), limit: self.opts.list_read_timeout() };
                let (inbox, at, at_number) = (self.params.inbox, anchor.hash, anchor.number);
                let fetch = async move {
                    fetch_fallback_keys(&l1, inbox, hash, at, at_number, 0).await.map_err(|error| {
                        tracing::warn!(%hash, %error, "the own L1 gives no fallback key list yet");
                        hash
                    })
                };
                cache.fallback_flight = Some(FallbackFetch::spawn(hash, fetch));
            }
            cache.fallback_flight.as_ref().expect("task just initialized").result.clone()
        };
        let completed = wait_for_fetch(result).await;
        let mut cache = self.preparation_cache();
        if cache.fallback_flight.as_ref().is_some_and(|flight| flight.key == hash) {
            cache.fallback_flight = None;
        }
        cache.fallback_keys.insert(hash, completed?);
        Ok(())
    }

    /// The fallback key list with hash `hash` a proposal of this height fetched, if any.
    pub(super) fn prefetched_fallback_keys(&self, hash: B256) -> Option<FallbackKeys> {
        let cache = self.preparation_cache();
        cache.fallback_keys.get(&hash).cloned().or_else(|| {
            cache.fallback_flight.as_ref().filter(|flight| flight.key == hash)?.succeeded()
        })
    }
}
