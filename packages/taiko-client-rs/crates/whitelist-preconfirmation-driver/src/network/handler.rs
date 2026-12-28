//! Inbound message validation and rate-limiting for gossipsub topics.

use std::{
    collections::{HashMap, HashSet},
    hash::Hash,
    sync::Arc,
    time::{Duration, Instant},
};

use arc_swap::ArcSwap;

use alloy_primitives::{Address, B256};
use hashlink::LinkedHashMap;
use libp2p::{PeerId, gossipsub};

use crate::{
    codec::{DecodedUnsafePayload, block_signing_hash, recover_signer},
    payload::matches_block_hash,
};

/// Idle window after which per-peer rate-limiter buckets are pruned.
const RATE_LIMITER_PRUNE_WINDOW: Duration = Duration::from_secs(45);
/// Maximum request-rate in requests per minute for inbound gossipsub throttling.
const REQUEST_RATE_PER_MINUTE: f64 = 200.0;
/// Maximum number of tokens in each per-peer request limiter bucket.
const REQUEST_RATE_MAX_TOKENS: f64 = REQUEST_RATE_PER_MINUTE;
/// Initial token balance granted to a newly observed peer.
///
/// Starting below the max bucket cap reduces burst amplification from
/// short-lived peers while still allowing a small immediate request burst.
const REQUEST_RATE_INITIAL_TOKENS: f64 = 40.0;
/// Request token refill rate in tokens-per-second.
const REQUEST_RATE_REFILL_PER_SEC: f64 = REQUEST_RATE_PER_MINUTE / 60.0;
/// Maximum responses accepted per epoch, per block height, and per matching block hash.
const MAX_RESPONSES_ACCEPTABLE: usize = 3;
/// Maximum accepted preconfirmation payloads per execution layer height.
const MAX_PRECONF_BLOCKS_PER_HEIGHT: usize = 10;
/// Default bounded size for inbound dedupe and rate-limiter tracking maps.
const PRECONF_INBOUND_LRU_CAPACITY: usize = 1000;

/// Token bucket state for a single peer.
#[derive(Debug)]
struct TokenBucket {
    /// Remaining tokens in the bucket.
    tokens: f64,
    /// Last refill timestamp.
    last_refill: Instant,
}

impl TokenBucket {
    /// Construct a token bucket seeded to the configured initial balance.
    fn new(now: Instant) -> Self {
        Self { tokens: REQUEST_RATE_INITIAL_TOKENS, last_refill: now }
    }

    /// Refill tokens based on elapsed wall time and max cap.
    fn refill(&mut self, now: Instant, refill_per_sec: f64, max_tokens: f64) {
        let elapsed = now.saturating_duration_since(self.last_refill).as_secs_f64();
        self.tokens = (self.tokens + elapsed * refill_per_sec).min(max_tokens);
        self.last_refill = now;
    }

    /// Attempt to spend one token; returns true when successful.
    fn consume(&mut self, amount: f64) -> bool {
        if self.tokens < amount {
            return false;
        }
        self.tokens -= amount;
        true
    }
}

/// Per-peer request-rate limiter.
#[derive(Debug, Default)]
pub(crate) struct RateLimiter {
    /// Active token buckets keyed by peer id.
    buckets: HashMap<PeerId, TokenBucket>,
}

impl RateLimiter {
    /// Allow only when peer has available request tokens.
    fn allow(&mut self, from: PeerId, now: Instant) -> bool {
        self.prune(now, RATE_LIMITER_PRUNE_WINDOW);

        let entry = self.buckets.entry(from).or_insert_with(|| TokenBucket::new(now));
        entry.refill(now, REQUEST_RATE_REFILL_PER_SEC, REQUEST_RATE_MAX_TOKENS);
        entry.consume(1.0)
    }

    /// Drop buckets that have been inactive outside the configured window.
    fn prune(&mut self, now: Instant, window: Duration) {
        self.buckets
            .retain(|_, bucket| now.saturating_duration_since(bucket.last_refill) <= window);
    }
}

/// Height-window tracker for deduping payload hash per block height.
#[derive(Debug, Default)]
pub(crate) struct HeightSeenTracker {
    /// Seen hashes keyed by block height.
    pub(crate) seen_by_height: LinkedHashMap<u64, Vec<B256>>,
}

impl HeightSeenTracker {
    /// Record one accepted hash for the supplied block height when capacity remains.
    ///
    /// Returns `true` only when the hash was recorded successfully.
    pub(crate) fn try_accept(&mut self, height: u64, hash: B256, max_per_height: usize) -> bool {
        if self.seen_by_height.get(&height).is_some_and(|hashes| hashes.len() >= max_per_height) {
            return false;
        }

        self.seen_by_height.entry(height).or_insert_with(Vec::new).push(hash);
        if self.seen_by_height.len() > PRECONF_INBOUND_LRU_CAPACITY {
            self.seen_by_height.pop_front();
        }

        true
    }
}

/// Bounded count of accepted messages per key.
#[derive(Debug, Default)]
struct SeenCounter<K> {
    /// Accepted message counts.
    counts: LinkedHashMap<K, usize>,
}

impl<K: Eq + Hash> SeenCounter<K> {
    /// Whether another message for the key can still be accepted.
    fn can_accept(&self, key: &K, max_per_key: usize) -> bool {
        self.counts.get(key).is_none_or(|count| *count < max_per_key)
    }

    /// Count one accepted message for the key.
    fn mark(&mut self, key: K) {
        *self.counts.entry(key).or_insert(0) += 1;

        if self.counts.len() > PRECONF_INBOUND_LRU_CAPACITY {
            self.counts.pop_front();
        }
    }
}

/// Aggregate state machine for inbound gossipsub message validation.
#[derive(Debug)]
pub(crate) struct GossipsubInboundState {
    /// Chain ID for envelope signature domain.
    chain_id: u64,
    /// Lock-free shared set of allowed sequencer addresses, refreshed periodically from L1.
    operator_set: Arc<ArcSwap<HashSet<Address>>>,
    /// Request-ratelimiter for `requestPreconfBlocks`.
    request_rate: RateLimiter,
    /// EOS request limiter per peer.
    eos_rate: RateLimiter,
    /// EOS duplicate filter by epoch.
    eos_seen: SeenCounter<u64>,
    /// Deduplication by payload height for preconfirmation messages.
    pub(crate) preconf_seen_by_height: HeightSeenTracker,
    /// Deduplication by payload height for responses.
    response_seen_by_height: HeightSeenTracker,
    /// Per-peer limiter for hash checks of responses above the height quota.
    response_check_rate: RateLimiter,
    /// Responses accepted above the height quota, by block hash.
    matching_responses: SeenCounter<B256>,
}

impl GossipsubInboundState {
    /// Construct inbound state with a shared operator set for signer validation.
    pub(crate) fn new(chain_id: u64, operator_set: Arc<ArcSwap<HashSet<Address>>>) -> Self {
        Self {
            chain_id,
            operator_set,
            request_rate: RateLimiter::default(),
            eos_rate: RateLimiter::default(),
            eos_seen: SeenCounter::default(),
            preconf_seen_by_height: HeightSeenTracker::default(),
            response_seen_by_height: HeightSeenTracker::default(),
            response_check_rate: RateLimiter::default(),
            matching_responses: SeenCounter::default(),
        }
    }

    /// Validate a `requestPreconfBlocks` message.
    ///
    /// Repeated identical requests need no app-level dedupe: the message-id
    /// function hashes topic + data, so gossipsub's duplicate cache (120s)
    /// already drops them before they reach this handler. Only per-peer rate
    /// limiting remains.
    pub(crate) fn validate_request(
        &mut self,
        from: PeerId,
        now: Instant,
    ) -> gossipsub::MessageAcceptance {
        if !self.request_rate.allow(from, now) {
            return gossipsub::MessageAcceptance::Ignore;
        }

        gossipsub::MessageAcceptance::Accept
    }

    /// Validate an EOS request message and apply quota limits.
    pub(crate) fn validate_eos_request(
        &mut self,
        from: PeerId,
        epoch: u64,
        now: Instant,
    ) -> gossipsub::MessageAcceptance {
        if !self.eos_seen.can_accept(&epoch, MAX_RESPONSES_ACCEPTABLE) {
            return gossipsub::MessageAcceptance::Ignore;
        }

        if !self.eos_rate.allow(from, now) {
            return gossipsub::MessageAcceptance::Ignore;
        }

        self.eos_seen.mark(epoch);

        gossipsub::MessageAcceptance::Accept
    }

    /// Validate a preconfirmation payload gossip message.
    pub(crate) fn validate_preconf_blocks(
        &mut self,
        payload: &DecodedUnsafePayload,
    ) -> gossipsub::MessageAcceptance {
        match self.validate_preconf_block_signer(&payload.wire_signature, &payload.payload_bytes) {
            gossipsub::MessageAcceptance::Accept => self.validate_preconf_block_payload(payload),
            other => other,
        }
    }

    /// Recover and validate signer for preconfirmation payloads.
    fn validate_preconf_block_signer(
        &mut self,
        wire_signature: &[u8; 65],
        payload_bytes: &[u8],
    ) -> gossipsub::MessageAcceptance {
        let prehash = block_signing_hash(self.chain_id, payload_bytes);
        let signer = match recover_signer(prehash, wire_signature) {
            Ok(signer) => signer,
            Err(_) => return gossipsub::MessageAcceptance::Reject,
        };

        self.validate_signer(signer)
    }

    /// Checks basic response envelope shape: non-empty transactions, non-zero
    /// fee recipient, and non-zero block number.
    pub(crate) fn validate_response_shape(
        envelope: &crate::codec::WhitelistExecutionPayloadEnvelope,
    ) -> bool {
        !envelope.execution_payload.transactions.is_empty() &&
            envelope.execution_payload.fee_recipient != Address::ZERO &&
            envelope.execution_payload.block_number != 0
    }

    /// Verifies that the envelope carries a valid signature from an allowed sequencer.
    pub(crate) fn verify_envelope_signer(
        &self,
        envelope: &crate::codec::WhitelistExecutionPayloadEnvelope,
    ) -> bool {
        let Some(signature) = envelope.signature else {
            return false;
        };

        let prehash =
            block_signing_hash(self.chain_id, envelope.execution_payload.block_hash.as_slice());

        let signer = match recover_signer(prehash, &signature) {
            Ok(signer) => signer,
            Err(_) => return false,
        };

        matches!(self.validate_signer(signer), gossipsub::MessageAcceptance::Accept)
    }

    /// Validate payload fields and per-height uniqueness.
    fn validate_preconf_block_payload(
        &mut self,
        payload: &DecodedUnsafePayload,
    ) -> gossipsub::MessageAcceptance {
        if !Self::validate_response_shape(&payload.envelope) {
            return gossipsub::MessageAcceptance::Reject;
        }

        accept_by_height(
            &mut self.preconf_seen_by_height,
            &payload.envelope,
            MAX_PRECONF_BLOCKS_PER_HEIGHT,
        )
    }

    /// Validate a response payload including signature and signer authorization.
    ///
    /// The signature covers only the block hash. A response whose fields hash to it is the signed
    /// block, so it passes even when other responses have used up the quota of its height.
    pub(crate) fn validate_response(
        &mut self,
        from: PeerId,
        envelope: &crate::codec::WhitelistExecutionPayloadEnvelope,
        now: Instant,
    ) -> gossipsub::MessageAcceptance {
        if !Self::validate_response_shape(envelope) || !self.verify_envelope_signer(envelope) {
            return gossipsub::MessageAcceptance::Reject;
        }

        let acceptance =
            accept_by_height(&mut self.response_seen_by_height, envelope, MAX_RESPONSES_ACCEPTABLE);
        let hash = envelope.execution_payload.block_hash;
        if matches!(acceptance, gossipsub::MessageAcceptance::Ignore) &&
            self.matching_responses.can_accept(&hash, MAX_RESPONSES_ACCEPTABLE) &&
            self.response_check_rate.allow(from, now) &&
            matches_block_hash(envelope)
        {
            self.matching_responses.mark(hash);
            return gossipsub::MessageAcceptance::Accept;
        }

        acceptance
    }

    /// Validate a recovered signer against the shared operator set.
    fn validate_signer(&self, signer: Address) -> gossipsub::MessageAcceptance {
        if self.operator_set.load().contains(&signer) {
            gossipsub::MessageAcceptance::Accept
        } else {
            gossipsub::MessageAcceptance::Reject
        }
    }
}

/// Record an envelope's height/hash in `tracker`, accepting unless capacity is full.
///
/// Returns [`gossipsub::MessageAcceptance::Accept`] when the hash was newly recorded
/// for its height, otherwise [`gossipsub::MessageAcceptance::Ignore`].
fn accept_by_height(
    tracker: &mut HeightSeenTracker,
    envelope: &crate::codec::WhitelistExecutionPayloadEnvelope,
    max_per_height: usize,
) -> gossipsub::MessageAcceptance {
    let height = envelope.execution_payload.block_number;
    let hash = envelope.execution_payload.block_hash;

    if tracker.try_accept(height, hash, max_per_height) {
        gossipsub::MessageAcceptance::Accept
    } else {
        gossipsub::MessageAcceptance::Ignore
    }
}

#[cfg(test)]
mod tests {
    use alloy_signer::SignerSync;
    use alloy_signer_local::PrivateKeySigner;

    use super::*;
    use crate::{codec::WhitelistExecutionPayloadEnvelope, payload::tests::mainnet_response};

    const CHAIN_ID: u64 = 167_000;

    fn state(operator: &PrivateKeySigner) -> GossipsubInboundState {
        let operators = HashSet::from([operator.address()]);
        GossipsubInboundState::new(CHAIN_ID, Arc::new(ArcSwap::from_pointee(operators)))
    }

    fn sign(operator: &PrivateKeySigner, response: &mut WhitelistExecutionPayloadEnvelope) {
        let hash = response.execution_payload.block_hash;
        let prehash = block_signing_hash(CHAIN_ID, hash.as_slice());
        response.signature = Some(operator.sign_hash_sync(&prehash).unwrap().as_rsy());
    }

    /// Whether the node accepts one response from `peer`, with all responses at one instant.
    fn accepts(
        state: &mut GossipsubInboundState,
        now: Instant,
        peer: PeerId,
        response: &WhitelistExecutionPayloadEnvelope,
    ) -> bool {
        matches!(state.validate_response(peer, response, now), gossipsub::MessageAcceptance::Accept)
    }

    #[test]
    fn altered_responses_do_not_block_the_signed_block() {
        let operator = PrivateKeySigner::random();
        let mut block = mainnet_response();
        sign(&operator, &mut block);
        let mut other_block = block.clone();
        other_block.execution_payload.block_hash = B256::repeat_byte(1);
        sign(&operator, &mut other_block);

        for signed in [other_block, block.clone()] {
            let (mut state, now) = (state(&operator), Instant::now());
            let (peer, other_peer) = (PeerId::random(), PeerId::random());
            let mut altered = (0..).map(|gas_used| {
                let mut altered = signed.clone();
                altered.execution_payload.gas_used = gas_used;
                altered
            });

            for altered in altered.by_ref().take(MAX_RESPONSES_ACCEPTABLE) {
                assert!(accepts(&mut state, now, peer, &altered));
            }
            for altered in altered.by_ref().take(REQUEST_RATE_INITIAL_TOKENS as usize) {
                assert!(!accepts(&mut state, now, peer, &altered));
            }
            assert!(!accepts(&mut state, now, peer, &block));
            for _ in 0..MAX_RESPONSES_ACCEPTABLE {
                assert!(accepts(&mut state, now, other_peer, &block));
            }
            assert!(!accepts(&mut state, now, other_peer, &block));
        }
    }
}
