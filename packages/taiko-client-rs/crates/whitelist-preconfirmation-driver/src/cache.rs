//! In-memory caches and shared runtime state for whitelist preconfirmation envelopes.

use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use alloy_primitives::B256;
use hashlink::LinkedHashMap;
use tokio::sync::{Mutex, OwnedMutexGuard};

use crate::{
    codec::WhitelistExecutionPayloadEnvelope, error::Result,
    metrics::WhitelistPreconfirmationDriverMetrics, payload::matches_block_hash,
};

/// Maximum number of recently validated envelopes retained for serving responses.
const RECENT_ENVELOPE_CAPACITY: usize = 1024;
/// Maximum number of pending envelopes retained while waiting for parents.
const PENDING_ENVELOPE_CAPACITY: usize = 768;
/// Maximum number of EOS cache entries retained.
const EOS_CACHE_CAPACITY: usize = PENDING_ENVELOPE_CAPACITY;
/// Default cooldown, in seconds, between duplicate parent-hash requests.
const DEFAULT_REQUEST_COOLDOWN_SECS: u64 = 10;
/// L1 slot duration in seconds.
pub(crate) const SECONDS_PER_SLOT: u64 = 12;
/// One L1 epoch.
pub(crate) const L1_EPOCH_DURATION_SECS: u64 = SECONDS_PER_SLOT * 32;

/// Current Unix time in seconds.
pub(crate) fn unix_seconds() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
}

/// Shared mutable state for the whitelist preconfirmation driver.
///
/// Holds everything both the importer (P2P ingestion) and the API service
/// (REST build/status) need to observe: end-of-sequencing markers, the
/// envelopes that wait for import, the recently validated envelopes served to
/// request topics, and the most recently observed L2 head reported by `/status`.
#[derive(Debug, Clone)]
pub(crate) struct SharedPreconfState {
    /// End-of-sequencing markers tracked per epoch.
    end_of_sequencing_by_epoch: Arc<Mutex<LinkedHashMap<u64, B256>>>,
    /// Out-of-order envelopes waiting for import. An import or a local build holds this lock
    /// from the submission of its block until the older siblings of the block are gone, so a
    /// retry of one cannot replace the block.
    pending_envelopes: Arc<Mutex<EnvelopeCache>>,
    /// Recently validated envelopes retained for serving request-topic responses.
    recent_envelopes: Arc<Mutex<EnvelopeCache>>,
    /// Most recent L2 head observed by `/status` or advanced by locally inserted blocks,
    /// reported as a fallback when the head is unreadable. Seeded with the head at startup.
    last_reported_l2_head: Arc<AtomicU64>,
    /// Height and signed timestamp of recent preconfBlocks gossip, by block hash.
    pending_gossip: Arc<Mutex<HashMap<B256, (u64, u64)>>>,
}

impl SharedPreconfState {
    /// Create shared state seeded with the current L2 head block number.
    pub(crate) fn new(initial_l2_head: u64) -> Self {
        Self {
            end_of_sequencing_by_epoch: Arc::new(Mutex::new(LinkedHashMap::new())),
            pending_envelopes: Arc::new(Mutex::new(EnvelopeCache::with_capacity(
                PENDING_ENVELOPE_CAPACITY,
            ))),
            recent_envelopes: Arc::new(Mutex::new(EnvelopeCache::with_capacity(
                RECENT_ENVELOPE_CAPACITY,
            ))),
            last_reported_l2_head: Arc::new(AtomicU64::new(initial_l2_head)),
            pending_gossip: Default::default(),
        }
    }

    /// Record an EOS hash for the given epoch with bounded cache size.
    pub(crate) async fn record_end_of_sequencing(&self, epoch: u64, block_hash: B256) {
        let mut entries = self.end_of_sequencing_by_epoch.lock().await;
        entries.insert(epoch, block_hash);

        if entries.len() > EOS_CACHE_CAPACITY {
            let _ = entries.pop_front();
        }
    }

    /// Fetch EOS hash for an epoch, if known.
    pub(crate) async fn end_of_sequencing_for_epoch(&self, epoch: u64) -> Option<B256> {
        self.end_of_sequencing_by_epoch.lock().await.get(&epoch).copied()
    }

    /// Lock the envelopes that wait for import.
    pub(crate) async fn lock_pending(&self) -> OwnedMutexGuard<EnvelopeCache> {
        self.pending_envelopes.clone().lock_owned().await
    }

    /// Run the insertion of a block that this node builds on `parent`, then drop the envelopes
    /// that waited for import on the same parent.
    pub(crate) async fn insert_local_block<T>(
        &self,
        parent: &B256,
        insertion: impl Future<Output = Result<T>>,
    ) -> Result<T> {
        let mut pending = self.lock_pending().await;
        let outcome = insertion.await?;
        pending.remove_children(parent);
        WhitelistPreconfirmationDriverMetrics::set_cache_pending_count(pending.len());
        Ok(outcome)
    }

    /// Insert a validated envelope into the recent cache and refresh its gauge.
    pub(crate) async fn insert_recent(&self, envelope: Arc<WhitelistExecutionPayloadEnvelope>) {
        let mut recent = self.recent_envelopes.lock().await;
        recent.insert(envelope);
        WhitelistPreconfirmationDriverMetrics::set_cache_recent_count(recent.len());
    }

    /// Get a recently validated envelope by block hash.
    pub(crate) async fn get_recent(
        &self,
        hash: &B256,
    ) -> Option<Arc<WhitelistExecutionPayloadEnvelope>> {
        self.recent_envelopes.lock().await.get(hash).cloned()
    }

    /// Remove a recent envelope that is no longer safe to serve. A different envelope with the same
    /// block hash stays.
    pub(crate) async fn remove_recent(&self, envelope: &WhitelistExecutionPayloadEnvelope) {
        let hash = &envelope.execution_payload.block_hash;
        let mut recent = self.recent_envelopes.lock().await;
        if recent.get(hash).is_some_and(|served| **served == *envelope) {
            recent.remove(hash);
            WhitelistPreconfirmationDriverMetrics::set_cache_recent_count(recent.len());
        }
    }

    /// Track a preconfBlocks payload for [`Self::highest_unsafe`], ignoring timestamps more than
    /// one slot ahead.
    pub(crate) async fn record_pending_gossip(
        &self,
        envelope: &WhitelistExecutionPayloadEnvelope,
        now: u64,
    ) {
        let payload = &envelope.execution_payload;
        if payload.timestamp > now.saturating_add(SECONDS_PER_SLOT) {
            return;
        }
        let mut pending = self.pending_gossip.lock().await;
        pending.retain(|_, (_, timestamp)| now.saturating_sub(*timestamp) < L1_EPOCH_DURATION_SECS);
        pending.insert(payload.block_hash, (payload.block_number, payload.timestamp));
    }

    /// Drop pending gossip at or below a block this node built as the sequencer.
    pub(crate) async fn retire_pending_gossip(&self, height: u64) {
        self.pending_gossip.lock().await.retain(|_, (pending, _)| *pending > height);
    }

    /// Drop the pending gossip of a block on this node's chain. A broadcast at the same height on
    /// another fork stays, since that fork may still replace this node's chain.
    pub(crate) async fn retire_reached_gossip(&self, hash: &B256) {
        self.pending_gossip.lock().await.remove(hash);
    }

    /// Drop pending gossip at or below the confirmed tip whose block `canonical` returns at its
    /// height. A record at a height that holds another block may come from an L1 chain that this
    /// node has not derived yet, so it stays.
    pub(crate) async fn retire_confirmed_gossip<F, Fut>(&self, tip: u64, canonical: F)
    where
        F: Fn(u64) -> Fut,
        Fut: Future<Output = Option<B256>>,
    {
        let covered: Vec<(B256, u64)> = self
            .pending_gossip
            .lock()
            .await
            .iter()
            .filter(|(_, (height, _))| *height <= tip)
            .map(|(hash, (height, _))| (*hash, *height))
            .collect();
        for (hash, height) in covered {
            if canonical(height).await == Some(hash) {
                self.retire_reached_gossip(&hash).await;
            }
        }
    }

    /// Return the highest of the execution head and unexpired pending gossip. Pending gossip is
    /// read before and after the head, so a record retired or added during the read still counts.
    /// The head read runs apart from the importer and can predate a record, so it retires nothing.
    pub(crate) async fn highest_unsafe(
        &self,
        read_head: impl Future<Output = Option<u64>>,
        now: u64,
    ) -> u64 {
        let before = self.highest_pending(now).await;
        let head = self.reconcile_reported_head(read_head.await);
        head.max(before).max(self.highest_pending(now).await)
    }

    /// Return the highest unexpired pending gossip height, dropping expired records.
    async fn highest_pending(&self, now: u64) -> u64 {
        let mut pending = self.pending_gossip.lock().await;
        pending.retain(|_, (_, timestamp)| now.saturating_sub(*timestamp) < L1_EPOCH_DURATION_SECS);
        pending.values().map(|(height, _)| *height).max().unwrap_or(0)
    }

    /// Record `head` and return it; on `None`, return the last recorded head.
    pub(crate) fn reconcile_reported_head(&self, head: Option<u64>) -> u64 {
        match head {
            Some(head) => {
                self.last_reported_l2_head.store(head, Ordering::Relaxed);
                head
            }
            None => self.last_reported_l2_head.load(Ordering::Relaxed),
        }
    }

    /// Record a block this process just inserted (cached import or local build) so the
    /// `/status` fallback covers blocks inserted since the last successful head read.
    ///
    /// A plain store suffices: cached imports drain in ascending block order, local builds
    /// insert sequentially, and any successful status poll overwrites the value with the
    /// live head anyway.
    pub(crate) fn record_inserted_block(&self, block_number: u64) {
        self.last_reported_l2_head.store(block_number, Ordering::Relaxed);
    }
}

/// Cached envelope and its replacement policy.
#[derive(Debug)]
struct CachedEnvelope {
    /// Block data for import or serving.
    envelope: Arc<WhitelistExecutionPayloadEnvelope>,
    /// Only a pending response can be replaced by another response.
    is_response: bool,
}

/// Bounded in-memory envelope cache keyed by block hash with LRU-style eviction.
#[derive(Debug)]
pub(crate) struct EnvelopeCache {
    /// Fast lookup table keyed by payload block hash.
    entries: LinkedHashMap<B256, CachedEnvelope>,
    /// Maximum number of envelopes to retain.
    capacity: usize,
}

impl EnvelopeCache {
    /// Construct an envelope cache with a fixed capacity.
    pub fn with_capacity(capacity: usize) -> Self {
        let capacity = capacity.max(1);
        Self { entries: LinkedHashMap::with_capacity(capacity), capacity }
    }

    /// Insert or replace a cached envelope, refreshing its recency.
    pub fn insert(&mut self, envelope: Arc<WhitelistExecutionPayloadEnvelope>) {
        let hash = envelope.execution_payload.block_hash;
        self.entries.remove(&hash);
        self.entries.insert(hash, CachedEnvelope { envelope, is_response: false });
        self.evict_oldest();
    }

    /// Cache a response, or correct an earlier one that does not match its block hash without
    /// refreshing its recency.
    pub fn insert_response(&mut self, envelope: Arc<WhitelistExecutionPayloadEnvelope>) {
        let hash = envelope.execution_payload.block_hash;
        match self.entries.get_mut(&hash) {
            Some(entry) if entry.is_response && !matches_block_hash(&entry.envelope) => {
                entry.envelope = envelope;
            }
            Some(_) => {}
            None => {
                self.entries.insert(hash, CachedEnvelope { envelope, is_response: true });
                self.evict_oldest();
            }
        }
    }

    /// Evict oldest entries until capacity is satisfied.
    fn evict_oldest(&mut self) {
        while self.entries.len() > self.capacity {
            let _ = self.entries.pop_front();
        }
    }

    /// Remove a cached envelope by block hash.
    pub fn remove(&mut self, hash: &B256) -> Option<Arc<WhitelistExecutionPayloadEnvelope>> {
        self.entries.remove(hash).map(|entry| entry.envelope)
    }

    /// Remove the envelopes with this parent.
    pub fn remove_children(&mut self, parent: &B256) {
        self.entries.retain(|_, entry| entry.envelope.execution_payload.parent_hash != *parent);
    }

    /// Remove the envelopes that are older than the cached one with this hash and share its parent,
    /// so a retry of theirs cannot replace its block.
    pub fn remove_older_siblings(&mut self, hash: &B256) {
        let Some(parent) = self.get(hash).map(|envelope| envelope.execution_payload.parent_hash)
        else {
            return;
        };
        let mut older = true;
        self.entries.retain_with_order(|entry_hash, entry| {
            older &= entry_hash != hash;
            !older || entry.envelope.execution_payload.parent_hash != parent
        });
    }

    /// Returns all cached envelope hashes sorted by block number, and by age at one height, so the
    /// newest of several blocks at a height is imported last.
    pub fn sorted_hashes_by_block_number(&self) -> Vec<B256> {
        let mut hashes = self
            .entries
            .iter()
            .map(|(hash, entry)| (*hash, entry.envelope.execution_payload.block_number))
            .collect::<Vec<_>>();
        hashes.sort_by_key(|(_, block_number)| *block_number);
        hashes.into_iter().map(|(hash, _)| hash).collect()
    }

    /// Get a cached envelope by block hash.
    pub fn get(&self, hash: &B256) -> Option<&Arc<WhitelistExecutionPayloadEnvelope>> {
        self.entries.get(hash).map(|entry| &entry.envelope)
    }

    /// Returns true when the cache is empty.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Returns current number of cached envelopes.
    pub fn len(&self) -> usize {
        self.entries.len()
    }
}

/// Per-hash request throttle used to avoid repeatedly requesting the same missing parent.
#[derive(Debug)]
pub(crate) struct RequestThrottle {
    /// Minimum elapsed time required before re-requesting the same hash.
    cooldown: Duration,
    /// Last request time per hash.
    requested_at: HashMap<B256, Instant>,
}

impl Default for RequestThrottle {
    fn default() -> Self {
        Self::new(Duration::from_secs(DEFAULT_REQUEST_COOLDOWN_SECS))
    }
}

impl RequestThrottle {
    /// Create a request throttle with a custom cooldown.
    pub fn new(cooldown: Duration) -> Self {
        Self { cooldown, requested_at: HashMap::new() }
    }

    /// Remove hashes whose cooldown window has elapsed.
    fn prune_expired(&mut self, now: Instant) {
        let cooldown = self.cooldown;
        self.requested_at
            .retain(|_, last_request| now.saturating_duration_since(*last_request) < cooldown);
    }

    /// Return `true` if the hash should be requested at `now`, then records the request.
    pub fn should_request(&mut self, hash: B256, now: Instant) -> bool {
        self.prune_expired(now);

        match self.requested_at.get(&hash) {
            Some(last) if now.saturating_duration_since(*last) < self.cooldown => false,
            _ => {
                self.requested_at.insert(hash, now);
                true
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{future::ready, sync::Arc};

    use super::*;
    use crate::error::WhitelistPreconfirmationDriverError;

    fn sample_envelope(hash: B256, block_number: u64) -> WhitelistExecutionPayloadEnvelope {
        let mut envelope = crate::codec::tests::sample_envelope();
        envelope.execution_payload.block_hash = hash;
        envelope.execution_payload.block_number = block_number;
        envelope
    }

    fn envelope_on(
        parent: B256,
        hash: B256,
        block_number: u64,
    ) -> Arc<WhitelistExecutionPayloadEnvelope> {
        let mut envelope = sample_envelope(hash, block_number);
        envelope.execution_payload.parent_hash = parent;
        Arc::new(envelope)
    }

    #[test]
    fn envelope_cache_eviction_is_bounded() {
        let mut cache = EnvelopeCache::with_capacity(2);
        let h1 = B256::from([0x10u8; 32]);
        let h2 = B256::from([0x20u8; 32]);
        let h3 = B256::from([0x30u8; 32]);

        cache.insert(Arc::new(sample_envelope(h1, 1)));
        cache.insert(Arc::new(sample_envelope(h2, 2)));
        cache.insert(Arc::new(sample_envelope(h3, 3)));

        let hashes = cache.sorted_hashes_by_block_number();
        assert_eq!(hashes, vec![h2, h3]);
        assert_eq!(cache.len(), 2);
        assert!(cache.get(&h1).is_none());
    }

    #[test]
    fn envelope_cache_sorts_blocks_at_one_height_by_age() {
        let mut cache = EnvelopeCache::with_capacity(4);
        let h1 = B256::from([0x11u8; 32]);
        let h2 = B256::from([0x22u8; 32]);
        let h3 = B256::from([0x33u8; 32]);

        cache.insert(Arc::new(sample_envelope(h2, 7)));
        cache.insert(Arc::new(sample_envelope(h1, 7)));
        cache.insert(Arc::new(sample_envelope(h3, 8)));

        assert_eq!(cache.sorted_hashes_by_block_number(), vec![h2, h1, h3]);
    }

    #[test]
    fn envelope_cache_removes_only_older_siblings() {
        let mut cache = EnvelopeCache::with_capacity(5);
        let [older, other_parent, imported, newer, child] =
            [0x11, 0x22, 0x33, 0x44, 0x55].map(B256::repeat_byte);
        let parent = B256::repeat_byte(0x01);
        for (hash, number, parent) in [
            (older, 7, parent),
            (other_parent, 7, B256::repeat_byte(0x02)),
            (imported, 7, parent),
            (newer, 7, parent),
            (child, 8, imported),
        ] {
            cache.insert(envelope_on(parent, hash, number));
        }

        cache.remove_older_siblings(&B256::repeat_byte(0x66));
        assert_eq!(cache.len(), 5);

        cache.remove_older_siblings(&imported);
        assert_eq!(
            cache.sorted_hashes_by_block_number(),
            vec![other_parent, imported, newer, child]
        );
    }

    #[test]
    fn envelope_cache_duplicate_insert_refreshes_recency() {
        let mut cache = EnvelopeCache::with_capacity(2);
        let h1 = B256::from([0x44u8; 32]);
        let h2 = B256::from([0x55u8; 32]);
        let h3 = B256::from([0x66u8; 32]);

        cache.insert(Arc::new(sample_envelope(h1, 1)));
        cache.insert(Arc::new(sample_envelope(h2, 2)));
        cache.insert(Arc::new(sample_envelope(h1, 3)));
        cache.insert(Arc::new(sample_envelope(h3, 4)));

        assert!(cache.get(&h1).is_some());
        assert!(cache.get(&h2).is_none());
        assert!(cache.get(&h3).is_some());
        assert_eq!(cache.sorted_hashes_by_block_number().len(), 2);
    }

    #[test]
    fn request_throttle_applies_cooldown_per_hash() {
        let mut throttle = RequestThrottle::new(Duration::from_secs(10));
        let hash = B256::from([0xaau8; 32]);
        let now = Instant::now();

        assert!(throttle.should_request(hash, now));
        assert!(!throttle.should_request(hash, now + Duration::from_secs(5)));
        assert!(throttle.should_request(hash, now + Duration::from_secs(11)));
    }

    #[test]
    fn request_throttle_prunes_expired_hashes() {
        let mut throttle = RequestThrottle::new(Duration::from_secs(10));
        let h1 = B256::from([0x01u8; 32]);
        let h2 = B256::from([0x02u8; 32]);
        let h3 = B256::from([0x03u8; 32]);
        let now = Instant::now();

        assert!(throttle.should_request(h1, now));
        assert!(throttle.should_request(h2, now + Duration::from_secs(1)));
        assert_eq!(throttle.requested_at.len(), 2);

        assert!(throttle.should_request(h3, now + Duration::from_secs(25)));
        assert_eq!(throttle.requested_at.len(), 1);
        assert!(throttle.requested_at.contains_key(&h3));
    }

    #[tokio::test]
    async fn status_tracks_pending_gossip_until_catch_up() {
        let state = SharedPreconfState::new(100);
        let tip = sample_envelope(B256::repeat_byte(1), 460);
        let older = sample_envelope(B256::repeat_byte(2), 400);
        let now = tip.execution_payload.timestamp;
        state.record_pending_gossip(&tip, now).await;
        state.record_pending_gossip(&older, now).await;

        assert_eq!(state.highest_unsafe(ready(Some(100)), now).await, 460);
        assert_eq!(state.highest_unsafe(ready(Some(450)), now).await, 460);
        assert_eq!(state.highest_unsafe(ready(None), now).await, 460);
        assert_eq!(state.highest_unsafe(ready(Some(460)), now).await, 460);
        state.retire_reached_gossip(&tip.execution_payload.block_hash).await;
        state.retire_reached_gossip(&older.execution_payload.block_hash).await;
        assert_eq!(state.highest_unsafe(ready(Some(390)), now).await, 390);
    }

    #[tokio::test]
    async fn status_keeps_pending_gossip_when_head_is_unreadable() {
        let state = SharedPreconfState::new(461);
        let tip = sample_envelope(B256::repeat_byte(1), 460);
        let now = tip.execution_payload.timestamp;
        state.record_pending_gossip(&tip, now).await;

        assert_eq!(state.highest_unsafe(ready(None), now).await, 461);
        assert_eq!(state.highest_unsafe(ready(Some(458)), now).await, 460);
    }

    #[tokio::test]
    async fn status_keeps_pending_gossip_recorded_during_a_head_read() {
        let state = SharedPreconfState::new(461);
        let tip = sample_envelope(B256::repeat_byte(1), 460);
        let now = tip.execution_payload.timestamp;
        let stale_read = async {
            state.record_pending_gossip(&tip, now).await;
            Some(461)
        };

        assert_eq!(state.highest_unsafe(stale_read, now).await, 461);
        assert_eq!(state.highest_unsafe(ready(Some(458)), now).await, 460);
    }

    #[tokio::test]
    async fn status_keeps_pending_gossip_through_a_head_read_on_another_fork() {
        let state = SharedPreconfState::new(458);
        let tip = sample_envelope(B256::repeat_byte(1), 460);
        let now = tip.execution_payload.timestamp;
        state.record_pending_gossip(&tip, now).await;

        assert_eq!(state.highest_unsafe(ready(Some(461)), now).await, 461);
        assert_eq!(state.highest_unsafe(ready(Some(458)), now).await, 460);
    }

    #[tokio::test]
    async fn status_counts_pending_gossip_retired_during_a_head_read() {
        let state = SharedPreconfState::new(459);
        let tip = sample_envelope(B256::repeat_byte(1), 460);
        let now = tip.execution_payload.timestamp;
        state.record_pending_gossip(&tip, now).await;
        let read_before_import = async {
            state.retire_reached_gossip(&tip.execution_payload.block_hash).await;
            Some(459)
        };

        assert_eq!(state.highest_unsafe(read_before_import, now).await, 460);
    }

    #[tokio::test]
    async fn confirmed_tip_retires_only_canonical_pending_gossip() {
        let state = SharedPreconfState::new(465);
        let confirmed = sample_envelope(B256::repeat_byte(1), 458);
        let underived = sample_envelope(B256::repeat_byte(2), 456);
        let now = confirmed.execution_payload.timestamp;
        state.record_pending_gossip(&confirmed, now).await;
        state.record_pending_gossip(&underived, now).await;
        let orphaned = B256::repeat_byte(3);
        let canonical =
            |height| ready(Some(if height == 458 { B256::repeat_byte(1) } else { orphaned }));

        state.retire_confirmed_gossip(460, canonical).await;
        assert_eq!(state.highest_unsafe(ready(Some(455)), now).await, 456);
    }

    #[tokio::test]
    async fn status_ignores_expired_and_future_gossip() {
        let state = SharedPreconfState::new(100);
        let tip = sample_envelope(B256::repeat_byte(1), 460);
        let now = tip.execution_payload.timestamp;

        state.record_pending_gossip(&tip, now - SECONDS_PER_SLOT - 1).await;
        assert_eq!(state.highest_unsafe(ready(Some(100)), now).await, 100);
        state.record_pending_gossip(&tip, now).await;
        assert_eq!(state.highest_unsafe(ready(None), now + L1_EPOCH_DURATION_SECS - 1).await, 460);
        assert_eq!(state.highest_unsafe(ready(None), now + L1_EPOCH_DURATION_SECS).await, 100);
    }

    #[tokio::test]
    async fn local_block_drops_only_the_siblings_that_arrived_before_it() {
        let state = SharedPreconfState::new(0);
        let [older, other_parent, later] = [0x11, 0x22, 0x33].map(B256::repeat_byte);
        let parent = B256::repeat_byte(0x01);
        {
            let mut pending = state.lock_pending().await;
            pending.insert(envelope_on(parent, older, 7));
            pending.insert(envelope_on(B256::repeat_byte(0x02), other_parent, 7));
        }

        let rejected = async { Err::<(), _>(WhitelistPreconfirmationDriverError::p2p("rejected")) };
        assert!(state.insert_local_block(&parent, rejected).await.is_err());
        assert_eq!(
            state.lock_pending().await.sorted_hashes_by_block_number(),
            vec![older, other_parent]
        );

        let build = state.insert_local_block(&parent, async {
            tokio::task::yield_now().await;
            Ok(())
        });
        let arrival = async { state.lock_pending().await.insert(envelope_on(parent, later, 7)) };
        let (built, ()) = tokio::join!(build, arrival);
        built.unwrap();
        assert_eq!(
            state.lock_pending().await.sorted_hashes_by_block_number(),
            vec![other_parent, later]
        );
    }

    #[tokio::test]
    async fn shared_state_removes_only_the_given_recent_envelope() {
        let state = SharedPreconfState::new(0);
        let [older, hash, newer] = [0x41, 0x42, 0x43].map(B256::repeat_byte);
        for (number, hash) in [(7, older), (8, hash), (9, newer)] {
            state.insert_recent(Arc::new(sample_envelope(hash, number))).await;
        }

        let mut other_copy = sample_envelope(hash, 8);
        other_copy.execution_payload.gas_limit += 1;
        state.remove_recent(&other_copy).await;
        assert!(state.get_recent(&hash).await.is_some());

        state.remove_recent(&sample_envelope(hash, 8)).await;
        assert!(state.get_recent(&hash).await.is_none());
        assert!(state.get_recent(&older).await.is_some());
        assert!(state.get_recent(&newer).await.is_some());
    }
}
