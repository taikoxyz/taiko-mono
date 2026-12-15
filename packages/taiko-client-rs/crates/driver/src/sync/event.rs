//! Event sync logic.

use std::{
    collections::{HashSet, VecDeque},
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use alloy::{
    eips::{BlockId, BlockNumberOrTag, eip1898::RpcBlockHash},
    primitives::{Address, B256, U256},
    sol_types::SolEvent,
};
use alloy_consensus::TxEnvelope;
use alloy_provider::Provider;
use alloy_rpc_types::{Log, Transaction as RpcTransaction, eth::Block as RpcBlock};
use alloy_sol_types::SolCall;
use anyhow::anyhow;
use bindings::{anchor::Anchor::anchorV4Call, inbox::Inbox::Proposed};
use event_scanner::{EventFilter, Notification, ScannerError, ScannerMessage};
use tokio::{
    spawn,
    sync::{Mutex as AsyncMutex, Notify, mpsc, oneshot},
    time::{MissedTickBehavior, interval, sleep, timeout},
};
use tokio_retry::{RetryIf, strategy::ExponentialBackoff};
use tokio_stream::StreamExt;
use tracing::{debug, error, info, instrument, warn};

use super::{
    SyncError, SyncStage,
    checkpoint_resume_head::CheckpointResumeHead,
    confirmed_sync::{ConfirmedSyncSnapshot, build_confirmed_sync_snapshot},
    contract_rpc_error,
    error::EngineSubmissionError,
    handoff::CompletedProposal,
    is_finalized_block_not_found, is_historical_state_unavailable,
};
use crate::{
    config::DriverConfig,
    derivation::{
        DerivationError, ShastaDerivationPipeline, pipeline::shasta::pipeline::ReplayParent,
    },
    driver::UnzenOrigin,
    error::DriverError,
    metrics::DriverMetrics,
    production::{
        BlockProductionPath, CanonicalL1ProductionPath, PreconfPayload, PreconfSubmissionOutcome,
        PreconfirmationPath, ProductionInput, ProductionRouter, path::EngineBlockOutcome,
    },
};

use alloy_rpc_types_engine::PayloadId;
use rpc::{RpcClientError, blob::BlobDataSource, client::Client};

/// Result of processing a single proposal log inside `process_log_batch`.
enum ProposalLogResult {
    /// The proposal log derived successfully into one or more engine outcomes.
    Processed(Vec<EngineBlockOutcome>),
    /// The proposal log was proven orphaned by an L1 reorg and should be skipped.
    SkippedOrphaned,
}

/// Stable identity of a proposal log that completed processing in this event-syncer run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct ProcessedProposalLog {
    /// L1 block containing the proposal log.
    block_number: u64,
    /// Hash of the L1 block containing the proposal log.
    block_hash: B256,
    /// Hash of the transaction that emitted the proposal log.
    transaction_hash: B256,
    /// Index of the proposal log within its L1 block.
    log_index: u64,
}

impl ProcessedProposalLog {
    /// Build an identity only when every field required for exact replay matching is present.
    fn from_log(log: &Log) -> Option<Self> {
        Some(Self {
            block_number: log.block_number?,
            block_hash: log.block_hash?,
            transaction_hash: log.transaction_hash?,
            log_index: log.log_index?,
        })
    }
}

/// Proposal logs processed successfully by the current event-syncer run.
#[derive(Debug, Default)]
struct ProcessedProposalLogCache {
    /// Exact identities used to recognize reconnect replays.
    entries: HashSet<ProcessedProposalLog>,
    /// Insertion order used to bound memory without affecting correctness.
    insertion_order: VecDeque<ProcessedProposalLog>,
}

/// Maximum number of successfully processed proposal logs retained for reconnect deduplication.
///
/// Eviction only causes an old log to be derived again; it never causes new log data to be
/// skipped. The capacity comfortably covers the normal reorg-unsafe proposal window.
const PROCESSED_PROPOSAL_LOG_CACHE_CAPACITY: usize = 1024;

impl ProcessedProposalLogCache {
    /// Remove exact proposal-log replays while retaining new or incompletely identified logs.
    fn retain_unprocessed(&self, logs: Vec<Log>) -> Vec<Log> {
        logs.into_iter()
            .filter(|log| {
                ProcessedProposalLog::from_log(log)
                    .is_none_or(|identity| !self.entries.contains(&identity))
            })
            .collect()
    }

    /// Record proposal logs only after their whole scanner batch completes successfully.
    fn record_processed(&mut self, logs: &[Log]) {
        for identity in logs.iter().filter_map(ProcessedProposalLog::from_log) {
            if !self.entries.insert(identity) {
                continue;
            }
            self.insertion_order.push_back(identity);
            if self.entries.len() > PROCESSED_PROPOSAL_LOG_CACHE_CAPACITY &&
                let Some(oldest) = self.insertion_order.pop_front()
            {
                self.entries.remove(&oldest);
            }
        }
    }

    /// Forget processed logs above a reported common ancestor before replaying the new branch.
    fn invalidate_after(&mut self, common_ancestor: u64) {
        self.entries.retain(|identity| identity.block_number <= common_ancestor);
        self.insertion_order.retain(|identity| identity.block_number <= common_ancestor);
    }
}

/// Finalized-ancestry proof state for a proposal log's source L1 block.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProposalLogCanonicality {
    /// The log block hash matches the ancestor at its height on the finalized chain.
    Canonical,
    /// The finalized chain contains a different block hash at the log's height.
    Orphaned,
    /// Finality or ancestry data is insufficient to make a permanent decision.
    Unproven,
}

/// Retry decision attached to a failed proposal-processing attempt.
///
/// The decision is made where the full context is available (error class plus the canonical
/// proof of the source log), so the retry predicate never has to re-derive it: only `Abort`
/// stops the retry loop.
enum ProposalRetryError {
    /// Deterministic failure on a proven-canonical log; retrying cannot change the outcome.
    Abort(DriverError),
    /// Transient or unproven failure; the attempt should be retried.
    Retry(DriverError),
}

impl ProposalRetryError {
    /// Unwrap the underlying driver error regardless of the retry decision.
    fn into_inner(self) -> DriverError {
        match self {
            ProposalRetryError::Abort(err) | ProposalRetryError::Retry(err) => err,
        }
    }
}

/// Default timeout for preconfirmation payload submission.
///
/// Covers both the enqueue operation and awaiting the processing response.
const PRECONFIRMATION_PAYLOAD_SUBMIT_TIMEOUT: Duration = Duration::from_secs(24);
/// Timeout for best-effort `head_l1_origin` reset after an event-scanner reorg.
const REORG_HEAD_L1_ORIGIN_RESET_TIMEOUT: Duration = Duration::from_secs(12);
/// Interval between confirmed-sync probe retries while preconfirmation ingress is closed.
///
/// Reopening must not depend on the next scanner item: the scanner filters empty log batches
/// and emits `SwitchingToLive` once per generation, so a transiently failed probe on a quiet
/// inbox would otherwise leave ingress closed until an unrelated proposal event arrives — which
/// a closed ingress itself suppresses on a preconfirmation-driven chain.
const CONFIRMED_SYNC_PROBE_RETRY_INTERVAL: Duration = Duration::from_secs(6);
/// Maximum orphan-proof ancestry walk, in blocks between the log height and the finalized head.
///
/// Orphan candidates arrive on the live scanner path near the L1 head (catch-up ranges stream
/// only canonical logs) and the proof first runs once finality reaches the log height, so the
/// walk normally spans the finality lag (~2 epochs). The cap guards the practically
/// unreachable deep case, which stays retryable.
const MAX_ORPHAN_PROOF_ANCESTRY_WALK: u64 = 512;
/// Finalized L1 snapshot used to derive a fail-closed, non-reorgable resume target.
#[derive(Debug, Clone, Copy)]
struct FinalizedL1Snapshot {
    /// Finalized L1 block number.
    block_number: u64,
    /// Hash of the finalized L1 block.
    block_hash: B256,
    /// Proposal id considered finalized-safe at this snapshot.
    finalized_safe_proposal_id: u64,
}

/// Bootstrap state produced while resolving the event scanner start point.
#[derive(Debug, Clone, Copy)]
struct EventStreamStartPoint {
    /// L1 block number used as scanner start anchor.
    anchor_block_number: u64,
    /// Proposal id used to bootstrap derivation state.
    initial_proposal_id: u64,
    /// Confirmed L2 tip established before live scanning.
    bootstrap_confirmed_tip: u64,
    /// Whether L1 reported a finalized block during bootstrap.
    l1_finality_seen: bool,
}

/// Resume point plus an optional independently authenticated parent for stale-table recovery.
struct HandoffReplayStart {
    /// Inclusive scanner and proposal replay boundaries.
    start: EventStreamStartPoint,
    /// Exact finalized proof block, bypassing stale batch-map parent resolution.
    parent: Option<ReplayParent>,
}

/// Decide whether a confirmed-sync probe is still needed.
fn should_probe_confirmed_sync(
    preconfirmation_enabled: bool,
    preconf_ingress_spawned: bool,
    preconf_ingress_ready: bool,
    scanner_live: bool,
) -> bool {
    preconfirmation_enabled && scanner_live && (!preconf_ingress_spawned || !preconf_ingress_ready)
}

/// Resolve confirmed-sync probe readiness from a probe result.
///
/// Any probe error keeps ingress closed (fail-closed) until a later successful probe.
fn resolve_confirmed_sync_probe(
    confirmed_sync_probe: Result<ConfirmedSyncSnapshot, SyncError>,
) -> bool {
    match confirmed_sync_probe {
        Ok(snap) => snap.is_ready(),
        Err(_) => false,
    }
}

/// Resolve the L2 block number that event sync should use as its resume source, paired with a
/// static label naming the chosen source so the caller's log cannot diverge from the decision.
///
/// Any missing source is treated as a hard error to avoid silently falling back to an unsafe
/// resume point such as `Latest`, which can include local preconfirmation-only blocks.
fn resolve_resume_head_block_number(
    checkpoint_configured: bool,
    checkpoint_synced_head: Option<u64>,
    head_l1_origin_block_id: Option<u64>,
    rpc_l2_block_number: Option<u64>,
) -> Result<(u64, &'static str), SyncError> {
    if checkpoint_configured {
        return checkpoint_synced_head
            .map(|head| (head, "checkpoint-synced head"))
            .ok_or(SyncError::MissingCheckpointResumeHead);
    }
    match (head_l1_origin_block_id, rpc_l2_block_number) {
        (Some(origin), Some(rpc)) if rpc_head_is_safer_than_origin(rpc, origin) => {
            Ok((rpc, "lower rpc block number (instead of local head_l1_origin)"))
        }
        (Some(origin), _) => Ok((origin, "local head_l1_origin")),
        // Genesis fallback: no local origin yet and the RPC reports block 0, i.e. a brand-new
        // chain bootstrapped from genesis.
        (None, Some(0)) => Ok((0, "genesis fallback (head_l1_origin unavailable)")),
        (None, _) => Err(SyncError::MissingHeadL1OriginResume),
    }
}

/// A non-zero RPC head strictly behind the local origin pointer is a safer resume point (zero is
/// reserved for the genesis fallback path, and an equal/higher head offers no extra safety).
fn rpc_head_is_safer_than_origin(rpc_l2_block_number: u64, head_l1_origin_block_id: u64) -> bool {
    rpc_l2_block_number != 0 && rpc_l2_block_number < head_l1_origin_block_id
}

/// Resolve the target proposal id and finalized-safe proposal id, accounting for the
/// finalized snapshot being unavailable on fresh chains.
///
/// - When finalization is available, target is bounded by `min(resume, finalized_safe)`.
/// - When finalization is unavailable, both values reset to 0 so the caller can replay from the
///   inbox activation block. This is safe because derivation is idempotent (the engine skips
///   already-known blocks).
fn resolve_target_with_optional_finalization(
    resume_proposal_id: u64,
    finalized_safe_proposal_id: Option<u64>,
) -> (u64, u64) {
    match finalized_safe_proposal_id {
        Some(safe_id) => (resume_proposal_id.min(safe_id), safe_id),
        None => (0, 0),
    }
}

/// Fallback strategy when the execution engine has no batch mapping for the resume target.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MissingBatchMappingFallback {
    /// Extract the scanner anchor from the resume head block itself.
    UseResumeHead,
    /// Restart derivation from proposal zero, scanning from the inbox activation block.
    ReplayFromActivation,
}

/// Decide how to bootstrap when no batch mapping exists for the target proposal.
///
/// Blocks reached via checkpoint/P2P sync bypass derivation, so the engine's custom tables hold
/// no rows for them and the lookup reports the match at head as uncertain. When the target is
/// the resume head's own proposal, the resume head block substitutes for the mapped target
/// block: it belongs to the target proposal, and every later proposal is included on L1 after
/// that proposal's anchor. This arm also covers the genesis bootstrap, where the zero target
/// resolves its anchor through the genesis block's activation fallback. When the finalized
/// bound rewound the target below the resume proposal, no local substitute exists and
/// derivation replays from the activation block instead — safe because derivation is
/// idempotent and no proposal events exist before activation.
fn resolve_missing_batch_mapping_fallback(
    target_proposal_id: u64,
    resume_proposal_id: u64,
) -> MissingBatchMappingFallback {
    if target_proposal_id == resume_proposal_id {
        MissingBatchMappingFallback::UseResumeHead
    } else {
        MissingBatchMappingFallback::ReplayFromActivation
    }
}

/// Resolve the reconnect start block after a scanner interruption.
///
/// - Rewind one block from the last seen height to cover partial delivery from the boundary block.
/// - If a finalized L1 block exists behind that overlap point, rewind all the way to finalized so
///   reconnect replays the entire reorg-unsafe window.
/// - If L1 has not finalized any block yet, fall back to the original startup anchor to avoid
///   skipping potentially replaced historical logs on fresh chains.
fn resolve_reconnect_start_block(
    last_seen_l1_block_number: u64,
    finalized_l1_block_number: Option<u64>,
    startup_anchor_block_number: u64,
) -> u64 {
    let overlap_start_block_number = last_seen_l1_block_number.saturating_sub(1);
    finalized_l1_block_number
        .map_or(startup_anchor_block_number, |finalized| overlap_start_block_number.min(finalized))
}

/// Base delay before the first reconnect attempt after a failed scanner generation.
const SCANNER_RECONNECT_BACKOFF_BASE: Duration = Duration::from_secs(1);

/// Compute the scanner reconnect delay for the given consecutive-failure count.
///
/// Delays double from [`SCANNER_RECONNECT_BACKOFF_BASE`] per consecutive failed scanner
/// generation and cap at the configured retry interval: a transient L1 hiccup (a single
/// canceled poll) reconnects within a second instead of paying the full flat interval, while
/// a persistent outage settles at the configured pace.
fn scanner_reconnect_delay(retry_interval: Duration, consecutive_failures: u32) -> Duration {
    let mut delay = SCANNER_RECONNECT_BACKOFF_BASE.min(retry_interval);
    // A `Duration` can hold at most `u64::MAX` whole seconds, so 64 saturating doublings cover
    // every representable cap without allowing an unbounded loop for a saturated failure count.
    for _ in 0..consecutive_failures.min(u64::BITS) {
        delay = delay.saturating_mul(2).min(retry_interval);
        if delay == retry_interval {
            break;
        }
    }
    delay
}

/// Reconnect backoff state retained across event-scanner generations.
#[derive(Debug, Default)]
struct ScannerReconnectState {
    /// Consecutive generations that failed before processing successful live activity.
    consecutive_failures: u32,
    /// Whether the current generation has transitioned from replay into live scanning.
    generation_live: bool,
}

impl ScannerReconnectState {
    /// Start a new scanner generation in replay mode without discarding prior failures.
    fn begin_generation(&mut self) {
        self.generation_live = false;
    }

    /// Record the scanner's transition from historical replay into live scanning.
    fn mark_switching_to_live(&mut self) {
        self.generation_live = true;
    }

    /// Return whether the current scanner generation has transitioned into live scanning.
    fn is_live(&self) -> bool {
        self.generation_live
    }

    /// Reset accumulated failures after a scanner batch succeeds during live scanning.
    fn mark_successful_batch(&mut self) {
        if self.generation_live {
            self.consecutive_failures = 0;
        }
    }

    /// Record a failed generation and return the delay before its reconnect attempt.
    fn next_delay(&mut self, retry_interval: Duration) -> Duration {
        let delay = scanner_reconnect_delay(retry_interval, self.consecutive_failures);
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        delay
    }
}

/// Return whether a preconfirmation target is at or below the confirmed tip.
#[inline]
fn is_stale_preconf(block_number: u64, confirmed_tip: u64) -> bool {
    block_number <= confirmed_tip
}

/// Return whether a proposal-processing failure is a deterministic engine verdict.
///
/// Only a newPayload `INVALID` qualifies: it is the engine's judgement on the payload content
/// itself, so resubmitting the identical payload cannot change the answer and retrying forever
/// would stall event sync silently. `ACCEPTED` is excluded because taiko-geth returns it while
/// the parent state is temporarily unavailable, and forkchoice `INVALID` is excluded because it
/// can reflect an unknown or unprocessable head rather than the payload content (the engine
/// layer keeps both away from `InvalidBlock`). RPC transport failures, engine syncing, and
/// missing data stay retryable.
fn is_fatal_proposal_processing_error(err: &DriverError) -> bool {
    matches!(
        err,
        DriverError::Sync(SyncError::Derivation(DerivationError::Engine(
            EngineSubmissionError::InvalidBlock(..)
        )))
    )
}

/// Responsible for following inbox events and updating the L2 execution engine accordingly.
pub struct EventSyncer {
    /// RPC client shared with derivation pipeline.
    rpc: Client,
    /// Static driver configuration.
    cfg: DriverConfig,
    /// Beacon-sync checkpoint head shared by the sync pipeline.
    checkpoint_resume_head: Arc<CheckpointResumeHead>,
    /// Shared blob data source used for manifest fetches.
    blob_source: Arc<BlobDataSource>,
    /// Optional preconfirmation ingress sender for external producers.
    preconf_tx: Option<PreconfSender>,
    /// Preconfirmation ingress receiver, moved exactly once into the ingress loop.
    preconf_rx: Mutex<Option<PreconfReceiver>>,
    /// Indicates whether strict preconfirmation ingress gating has been satisfied and
    /// the ingress loop is ready to accept submissions.
    preconf_ingress_ready: Arc<AtomicBool>,
    /// Notifier signaled when strict ingress gating is satisfied and the loop becomes ready.
    preconf_ingress_notify: Arc<Notify>,
}

/// Maximum number of buffered preconfirmation payloads before backpressure applies.
///
/// When the channel is full, senders will block until space is available.
const PRECONF_CHANNEL_CAPACITY: usize = 1024;

/// Type aliases for preconfirmation payload channels.
/// Sender side of the preconfirmation ingress queue.
type PreconfSender = mpsc::Sender<PreconfJob>;
/// Receiver side of the preconfirmation ingress queue.
type PreconfReceiver = mpsc::Receiver<PreconfJob>;

/// A preconfirmation payload submission job.
///
/// Wraps a payload and a oneshot channel for returning the processing result
/// back to the caller.
///
/// The channel indirection is deliberate and load-bearing: injections run inside the
/// ingress loop's own task, so a submitter whose future is dropped mid-await (for
/// example an axum handler cancelled by a client disconnect) cannot cancel an engine
/// injection already in flight. Do not replace this queue with direct router calls
/// from submitter tasks.
pub struct PreconfJob {
    /// The preconfirmation payload to be processed.
    payload: Arc<PreconfPayload>,
    /// Oneshot channel to send the processing result back to the caller.
    respond_to: oneshot::Sender<Result<PreconfSubmissionOutcome, DriverError>>,
}

/// Return the block hash of the local L2 block the provided preconfirmation payload already
/// materialized into, or `None` when it is not materialized.
///
/// Materialization requires both the per-block L1 origin record and the execution header to match
/// the payload attributes previously submitted to the engine. The returned hash is the one
/// observed by this check, so callers can bind their follow-up reads to the exact block that
/// satisfied the comparison rather than re-resolving by height.
async fn materialized_preconfirmation_block_hash(
    rpc: &Client,
    payload: &PreconfPayload,
) -> Result<Option<B256>, DriverError> {
    let block_number = payload.block_number();
    let expected_payload = payload.payload();
    let Some(origin) = rpc.l1_origin_by_id(U256::from(block_number)).await? else {
        return Ok(None);
    };
    // Treat a zero build-payload id as an uninitialized origin record so we fail closed and
    // re-submit rather than falsely acknowledging a materialized payload.
    if origin.build_payload_args_id == [0u8; 8] ||
        origin.build_payload_args_id != expected_payload.l1_origin.build_payload_args_id
    {
        return Ok(None);
    }

    let Some(block) = rpc
        .l2_provider
        .get_block_by_number(BlockNumberOrTag::Number(block_number))
        .await
        .map_err(|err| DriverError::Rpc(RpcClientError::Provider(err.to_string())))?
    else {
        return Ok(None);
    };
    let header = &block.header;

    if header.parent_hash != payload.expected_parent_hash() {
        return Ok(None);
    }
    if origin.l2_block_hash != B256::ZERO && header.hash != origin.l2_block_hash {
        return Ok(None);
    }
    if header.number != block_number {
        return Ok(None);
    }
    if header.beneficiary != expected_payload.payload_attributes.suggested_fee_recipient {
        return Ok(None);
    }
    if header.mix_hash != expected_payload.payload_attributes.prev_randao {
        return Ok(None);
    }
    if header.gas_limit != expected_payload.block_metadata.gas_limit {
        return Ok(None);
    }
    if header.timestamp != expected_payload.payload_attributes.timestamp {
        return Ok(None);
    }
    if header.extra_data != expected_payload.block_metadata.extra_data {
        return Ok(None);
    }

    let matches_base_fee = matches!(
        header.base_fee_per_gas,
        Some(base_fee) if U256::from(base_fee) == expected_payload.base_fee_per_gas
    );
    Ok(matches_base_fee.then_some(header.hash))
}

impl EventSyncer {
    /// Build the production router with the enabled paths.
    fn build_router(
        &self,
        derivation: Arc<ShastaDerivationPipeline>,
    ) -> Arc<AsyncMutex<ProductionRouter>> {
        let canonical_path: Arc<dyn BlockProductionPath + Send + Sync> = Arc::new(
            CanonicalL1ProductionPath::new(derivation.clone(), Arc::new(self.rpc.clone())),
        );

        // The preconfirmation path is only registered when preconfirmation is enabled.
        let preconf_path = self.cfg.preconfirmation_enabled.then(|| {
            Arc::new(PreconfirmationPath::new(self.rpc.clone()))
                as Arc<dyn BlockProductionPath + Send + Sync>
        });

        Arc::new(AsyncMutex::new(ProductionRouter::new(canonical_path, preconf_path)))
    }

    /// Spawn the preconfirmation ingress processing loop.
    ///
    /// The event loop is the sole owner of the ingress readiness gate: it opens the gate after
    /// spawning this loop (and on later probe-passed reopens) and closes it under the router
    /// lock during scanner reconnects. This loop only reads the gate per job, so a spawn racing
    /// a reconnect close can never reopen the gate.
    fn spawn_preconf_ingress(
        &self,
        router: Arc<AsyncMutex<ProductionRouter>>,
        mut rx: PreconfReceiver,
        rpc: Client,
        ready_flag: Arc<AtomicBool>,
    ) {
        spawn(async move {
            // Start consuming externally supplied preconfirmation payloads after strict event-sync
            // gating has allowed ingress to start.
            info!(
                queue_capacity = PRECONF_CHANNEL_CAPACITY,
                "started preconfirmation ingress loop"
            );
            while let Some(job) = rx.recv().await {
                // Track current backlog before processing this job.
                DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
                let start = Instant::now();
                let block_number = job.payload.block_number();
                let router_guard = router.lock().await;
                // Re-check ingress readiness under the router lock: the event loop closes the
                // gate when the scanner drops into a replay window, and jobs that were already
                // queued (or raced past the submit-side readiness check) must not inject
                // against a stale confirmed boundary mid-replay. Replay derivation serializes
                // on the same lock, so a closed gate observed here is authoritative.
                if !ready_flag.load(Ordering::Acquire) {
                    warn!(
                        block_number,
                        "rejecting queued preconfirmation payload while ingress is closed"
                    );
                    let _ = job.respond_to.send(Err(DriverError::PreconfIngressNotReady));
                    DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
                    continue;
                }
                // All remaining checks run while holding the router lock so event-sync updates
                // and sibling injections cannot race this preconfirmation submission.
                // On genesis chains head_l1_origin is not yet written; default to 0 so
                // the staleness check passes for any block_number >= 1.  This matches the
                // Go driver's `checkMessageBlockNumber` which skips the check when nil.
                let head_l1_origin_block_id = match rpc.head_l1_origin().await {
                    Ok(Some(origin)) => origin.block_id.to::<u64>(),
                    Ok(None) => 0,
                    Err(err) => {
                        error!(?err, block_number, "failed to read head_l1_origin in ingress loop");
                        let _ = job.respond_to.send(Err(DriverError::Rpc(err)));
                        DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
                        continue;
                    }
                };
                if is_stale_preconf(block_number, head_l1_origin_block_id) {
                    DriverMetrics::preconf_stale_dropped_total().inc();
                    DriverMetrics::preconf_stale_dropped_ingress_total().inc();
                    warn!(
                        block_number,
                        head_l1_origin_block_id,
                        "dropping stale preconfirmation payload in ingress loop"
                    );
                    let _ = job.respond_to.send(Ok(PreconfSubmissionOutcome::Stale));
                    DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
                    continue;
                }
                // Decide materialization inside the serialized section and bind the outcome to
                // the exact observed block hash: once the lock is released a same-height sibling
                // can become canonical, so callers must never re-resolve the block by height.
                match materialized_preconfirmation_block_hash(&rpc, job.payload.as_ref()).await {
                    Ok(Some(block_hash)) => {
                        debug!(
                            block_number,
                            build_payload_args_id = %PayloadId::new(job.payload.payload().l1_origin.build_payload_args_id),
                            %block_hash,
                            "preconfirmation payload is already materialized"
                        );
                        let _ = job
                            .respond_to
                            .send(Ok(PreconfSubmissionOutcome::AlreadyMaterialized { block_hash }));
                        DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
                        continue;
                    }
                    Ok(None) => {}
                    Err(err) => {
                        error!(
                            ?err,
                            block_number, "failed to check preconfirmation materialization state"
                        );
                        let _ = job.respond_to.send(Err(err));
                        DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
                        continue;
                    }
                }

                // Single-shot injection while holding router lock to avoid interleaving.
                let router_call = router_guard
                    .produce(ProductionInput::Preconfirmation(job.payload.clone()))
                    .await;

                let duration_secs = start.elapsed().as_secs_f64();
                DriverMetrics::preconf_injection_duration_seconds().observe(duration_secs);

                match router_call {
                    Ok(outcomes) => match outcomes.last() {
                        Some(outcome) => {
                            DriverMetrics::preconf_injection_success_total().inc();
                            let block_hash = outcome.block.header.hash;
                            info!(
                                block_number,
                                build_payload_args_id = %PayloadId::new(job.payload.payload().l1_origin.build_payload_args_id),
                                %block_hash,
                                duration_secs,
                                "preconfirmation payload injected"
                            );
                            // Return the produced block identity to the original sender.
                            let _ = job
                                .respond_to
                                .send(Ok(PreconfSubmissionOutcome::Inserted { block_hash }));
                        }
                        // The preconfirmation path always yields exactly one outcome; treat an
                        // empty result as a missing block rather than fabricating an identity.
                        None => {
                            DriverMetrics::preconf_injection_failures_total().inc();
                            error!(
                                block_number,
                                duration_secs, "preconfirmation injection returned no block"
                            );
                            let _ =
                                job.respond_to.send(Err(DriverError::BlockNotFound(block_number)));
                        }
                    },
                    Err(err) => {
                        DriverMetrics::preconf_injection_failures_total().inc();
                        error!(
                            ?err,
                            block_number,
                            build_payload_args_id = %PayloadId::new(job.payload.payload().l1_origin.build_payload_args_id),
                            duration_secs,
                            "preconfirmation processing failed"
                        );
                        // Surface the error to the original sender.
                        let _ = job.respond_to.send(Err(err));
                    }
                }
                DriverMetrics::preconf_queue_depth().set(rx.len() as f64);
            }
        });
    }

    /// Run one confirmed-sync probe and open preconfirmation ingress when it passes, spawning
    /// the ingress consumer on first open.
    ///
    /// Must only be called from the event-loop task so gate transitions keep a single owner: an
    /// open here is program-ordered with any later reconnect close performed by the same loop.
    async fn try_open_preconf_ingress(
        &self,
        router: &Arc<AsyncMutex<ProductionRouter>>,
        preconf_ingress_spawned: &mut bool,
    ) {
        let confirmed_sync_probe = self.confirmed_sync_snapshot().await;
        if let Err(err) = &confirmed_sync_probe {
            DriverMetrics::event_confirmed_sync_probe_errors_total().inc();
            warn!(?err, "confirmed-sync probe failed; keeping preconfirmation ingress closed");
            return;
        }
        if !resolve_confirmed_sync_probe(confirmed_sync_probe) {
            return;
        }
        let rx = self
            .preconf_rx
            .lock()
            .expect("preconfirmation receiver lock should not be poisoned")
            .take();
        if let Some(rx) = rx {
            self.spawn_preconf_ingress(
                router.clone(),
                rx,
                self.rpc.clone(),
                self.preconf_ingress_ready.clone(),
            );
            *preconf_ingress_spawned = true;
        }
        // The event loop is the sole owner of the ingress gate: opening it here rather than
        // inside the freshly spawned consumer cannot race a reconnect close, which the same
        // event-loop task performs in program order.
        if !self.preconf_ingress_ready.swap(true, Ordering::AcqRel) {
            info!("opened preconfirmation ingress after confirmed-sync probe");
            self.preconf_ingress_notify.notify_waiters();
        }
    }

    /// Close preconfirmation ingress ahead of a scanner replay window.
    ///
    /// The gate is stored closed before the router lock is touched: the lock is fair, so
    /// waiting on it first would let every already-queued ingress job acquire ahead of the
    /// close and inject after lag detection. Storing first bounds post-lag injection to the
    /// single job currently holding the lock; the acquire/release below is the barrier that
    /// lets that in-flight injection finish before replay derivation (which serializes on the
    /// same lock) begins, while every job dequeued afterwards observes the closed gate.
    ///
    /// Must only be called from the event-loop task, keeping gate transitions single-owner.
    async fn close_preconf_ingress(&self, router: &Arc<AsyncMutex<ProductionRouter>>) {
        if self.preconf_ingress_ready.swap(false, Ordering::AcqRel) {
            info!("closing preconfirmation ingress during event scanner reconnect");
        }
        drop(router.lock().await);
    }

    /// Resolve a proposal log's source block against finalized L1 ancestry.
    ///
    /// A permanent decision is returned only when finality has reached the log height and every
    /// required content-addressed ancestry hop is available and height-consistent. Mutable head
    /// views, missing data, and capped walks remain [`ProposalLogCanonicality::Unproven`].
    #[instrument(skip(self), level = "debug")]
    async fn proposal_log_canonicality(
        &self,
        block_hash: B256,
        log_block_number: Option<u64>,
    ) -> Result<ProposalLogCanonicality, SyncError> {
        let block = self
            .rpc
            .l1_provider
            .get_block_by_hash(block_hash)
            .await
            .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?;

        // Resolve the height to compare at, preferring the stored block's own header. Without
        // either source (the hash is gone and the log carried no number) there is no canonical
        // row to compare against, so no mismatch can be proven and the log stays retryable;
        // mined logs always carry a block number, making this fallback effectively unreachable.
        let Some(block_number) = block.map(|block| block.header.number).or(log_block_number) else {
            return Ok(ProposalLogCanonicality::Unproven);
        };

        // A canonical row is only immutable once its height is finalized. Above the finalized
        // height a mismatch can still be a transient view split (a load-balanced backend
        // lagging or briefly following a losing fork) rather than proof that the log's block
        // lost a reorg — and the scanner, having observed no reorg on its own view, would never
        // re-serve a wrongly skipped log. Stay retryable until the height finalizes.
        let finalized_block =
            match self.rpc.l1_provider.get_block_by_number(BlockNumberOrTag::Finalized).await {
                Ok(block) => block,
                Err(err)
                    if err.as_error_resp().is_some_and(|payload| {
                        is_finalized_block_not_found(payload.code, payload.message.as_ref())
                    }) =>
                {
                    None
                }
                Err(err) => return Err(SyncError::Rpc(RpcClientError::Provider(err.to_string()))),
            };
        let Some(finalized_block) = finalized_block else {
            return Ok(ProposalLogCanonicality::Unproven);
        };
        if finalized_block.header.number < block_number {
            return Ok(ProposalLogCanonicality::Unproven);
        }

        // The canonical hash at the log height is derived from the finalized block's own
        // parent-hash chain rather than a by-number read: no multi-request scheme observes one
        // chain snapshot (not even a JSON-RPC batch — its items execute against live state and,
        // on some backends, concurrently), while every hop below is a content-addressed by-hash
        // read that is identical across backends, load balancers, and fork-choice updates.
        // Missing or inconsistent ancestry data leaves the mismatch unproven, so the log stays
        // retryable.
        if finalized_block.header.number - block_number > MAX_ORPHAN_PROOF_ANCESTRY_WALK {
            warn!(
                block_number,
                finalized_block_number = finalized_block.header.number,
                "orphan-proof ancestry walk exceeds cap; keeping proposal log retryable"
            );
            return Ok(ProposalLogCanonicality::Unproven);
        }
        let mut cursor = finalized_block;
        while cursor.header.number > block_number.saturating_add(1) {
            let parent_number = cursor.header.number - 1;
            let parent = self
                .rpc
                .l1_provider
                .get_block_by_hash(cursor.header.parent_hash)
                .await
                .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?;
            let Some(parent) = parent else {
                return Ok(ProposalLogCanonicality::Unproven);
            };
            // Content addressing fixes the parent's height on honest data; treat anything else
            // as unproven rather than risking a non-terminating walk.
            if parent.header.number != parent_number {
                return Ok(ProposalLogCanonicality::Unproven);
            }
            cursor = parent;
        }
        let canonical_hash_at_height = if cursor.header.number == block_number {
            cursor.header.hash
        } else {
            cursor.header.parent_hash
        };

        Ok(if canonical_hash_at_height == block_hash {
            ProposalLogCanonicality::Canonical
        } else {
            ProposalLogCanonicality::Orphaned
        })
    }

    /// Decide whether a failed attempt on a proposal log aborts or keeps retrying.
    ///
    /// Aborting requires both a deterministic engine verdict on the payload content and an
    /// explicit finalized-ancestry proof of the source log. Unproven canonicality keeps the
    /// attempt retryable so event-side reorg processing can eventually skip a losing-fork log.
    fn classify_proposal_processing_failure(
        &self,
        err: DriverError,
        log: &Log,
        canonicality: ProposalLogCanonicality,
    ) -> ProposalRetryError {
        if !is_fatal_proposal_processing_error(&err) {
            warn!(
                ?err,
                tx_hash = ?log.transaction_hash,
                block_number = log.block_number,
                "proposal derivation failed; retrying"
            );
            return ProposalRetryError::Retry(err);
        }

        match canonicality {
            ProposalLogCanonicality::Canonical => {
                error!(
                    ?err,
                    tx_hash = ?log.transaction_hash,
                    block_number = log.block_number,
                    "proposal derivation hit a deterministic engine verdict on a \
                     proven-canonical log; aborting"
                );
                ProposalRetryError::Abort(err)
            }
            ProposalLogCanonicality::Orphaned | ProposalLogCanonicality::Unproven => {
                warn!(
                    ?err,
                    ?canonicality,
                    tx_hash = ?log.transaction_hash,
                    block_number = log.block_number,
                    "deterministic engine verdict but finalized ancestry does not prove the \
                     source log canonical; \
                     retrying"
                );
                ProposalRetryError::Retry(err)
            }
        }
    }

    /// Best-effort reset of `head_l1_origin` to the latest canonical proposal's last L2 block at
    /// the stable post-reorg boundary. If the L2 EE's confirmed boundary is left ahead of the
    /// post-reorg canonical chain, preconf and chain-syncer guards reject incoming blocks until
    /// the chain syncer rewinds. Lowering it here unblocks them immediately. All failures are
    /// non-fatal: log and return.
    async fn reset_head_l1_origin_after_reorg(&self, common_ancestor: u64) {
        let core_state = match self
            .rpc
            .shasta
            .inbox
            .getCoreState()
            .block(BlockId::Number(BlockNumberOrTag::Number(common_ancestor)))
            .call()
            .await
        {
            Ok(core_state) => core_state,
            Err(err) => {
                warn!(common_ancestor, %err, "failed to read core state for head_l1_origin reset");
                return;
            }
        };

        let next_proposal_id = core_state.nextProposalId.to::<u64>();
        if next_proposal_id <= 1 {
            info!(
                common_ancestor,
                next_proposal_id, "skipping head_l1_origin reset at genesis boundary"
            );
            return;
        }
        let proposal_id = next_proposal_id - 1;

        let block_id =
            match self.rpc.last_certain_block_id_by_batch_id(U256::from(proposal_id)).await {
                Ok(Some(block_id)) => block_id,
                Ok(None) => {
                    warn!(
                        common_ancestor,
                        proposal_id, "missing batch mapping; skipping head_l1_origin reset"
                    );
                    return;
                }
                Err(err) => {
                    warn!(
                        common_ancestor,
                        proposal_id,
                        ?err,
                        "failed to read batch mapping; skipping head_l1_origin reset"
                    );
                    return;
                }
            };

        match self.rpc.set_head_l1_origin(block_id).await {
            Ok(_) => info!(
                common_ancestor,
                proposal_id,
                %block_id,
                "reset head_l1_origin after reorg"
            ),
            Err(err) => warn!(
                common_ancestor,
                proposal_id,
                %block_id,
                ?err,
                "failed to reset head_l1_origin after reorg"
            ),
        }
    }

    /// Process a batch of proposal logs from the event scanner.
    async fn process_log_batch(
        &self,
        router: Arc<AsyncMutex<ProductionRouter>>,
        logs: Vec<Log>,
    ) -> Result<Option<CompletedProposal>, SyncError> {
        debug!(log_batch_size = logs.len(), "processing proposal log batch");

        let mut completed = None;
        for log in logs {
            let proposal_id = Proposed::decode_raw_log(log.topics(), log.data().data.as_ref())
                .map(|event| event.id.to::<u64>())
                .map_err(|e| SyncError::InvalidProposalLog {
                    reason: e.to_string(),
                    tx_hash: log.transaction_hash,
                    block_number: log.block_number,
                })?;

            debug!(
                block_number = log.block_number,
                transaction_hash = ?log.transaction_hash,
                "dispatching proposal log to derivation pipeline"
            );

            let Some(block_hash) = log.block_hash else {
                error!(
                    ?log.transaction_hash,
                    block_number = log.block_number,
                    "proposal log missing block hash"
                );
                return Err(SyncError::MissingProposalLogBlockHash {
                    tx_hash: log.transaction_hash,
                    block_number: log.block_number,
                });
            };

            // Retry proposal processing on transient errors; a deterministic engine verdict
            // aborts only once the source log is proven canonical on L1.
            let retry_strategy =
                ExponentialBackoff::from_millis(10).max_delay(Duration::from_secs(12));

            let syncer = self;
            let router = router.clone();
            let proposal_log = log.clone();
            let processing = RetryIf::start(
                retry_strategy,
                move || {
                    let router = router.clone();
                    let log = proposal_log.clone();
                    async move {
                        let router_call = {
                            // Lock router so L1 proposals and preconf inputs cannot interleave.
                            let router_guard = router.lock().await;
                            router_guard.produce(ProductionInput::L1ProposalLog(log.clone())).await
                        };

                        match router_call {
                            Ok(outcomes) => Ok(ProposalLogResult::Processed(outcomes)),
                            Err(err) => match syncer
                                .proposal_log_canonicality(block_hash, log.block_number)
                                .await
                            {
                                Ok(ProposalLogCanonicality::Orphaned) => {
                                    DriverMetrics::event_orphaned_proposal_logs_total().inc();
                                    warn!(
                                        ?err,
                                        block_number = log.block_number,
                                        block_hash = ?block_hash,
                                        transaction_hash = ?log.transaction_hash,
                                        "skipping permanently orphaned proposal log",
                                    );
                                    Ok(ProposalLogResult::SkippedOrphaned)
                                }
                                Ok(canonicality) => Err(syncer
                                    .classify_proposal_processing_failure(err, &log, canonicality)),
                                Err(recheck_err) => {
                                    warn!(
                                        ?err,
                                        ?recheck_err,
                                        tx_hash = ?log.transaction_hash,
                                        block_number = log.block_number,
                                        "proposal derivation failed and orphaned-log recheck errored; retrying"
                                    );
                                    // Surface the retryable recheck error instead of the
                                    // original failure: a fatal verdict may only abort after
                                    // the log is proven canonical, never while orphanhood is
                                    // still unresolved.
                                    Err(ProposalRetryError::Retry(DriverError::Sync(recheck_err)))
                                }
                            },
                        }
                    }
                },
                |err: &ProposalRetryError| matches!(err, ProposalRetryError::Retry(_)),
            )
            .await
            .map_err(ProposalRetryError::into_inner)
            .map_err(|err| match err {
                DriverError::Sync(sync_err) => sync_err,
                DriverError::Rpc(rpc_err) => SyncError::Rpc(rpc_err),
                other => SyncError::Other(anyhow!(other)),
            })?;

            let ProposalLogResult::Processed(outcomes) = processing else {
                continue;
            };

            if let Some(last_outcome) = outcomes.last() {
                // This evidence is emitted only after the whole serialized proposal call
                // returns, never from EL's per-block batch/head metadata.
                if let Some(l1_number) = log.block_number {
                    completed = Some(CompletedProposal {
                        proposal_id,
                        l1_number,
                        l1_hash: block_hash,
                        height: last_outcome.block_number(),
                        hash: last_outcome.block_hash(),
                    });
                }
                DriverMetrics::event_last_canonical_block_number()
                    .set(last_outcome.block_number() as f64);
            }

            info!(
                block_count = outcomes.len(),
                last_block = outcomes.last().map(|outcome| outcome.block_number()),
                last_hash = ?outcomes.last().map(|outcome| outcome.block_hash()),
                "successfully processed proposal into L2 blocks",
            );

            DriverMetrics::event_last_canonical_proposal_id().set(proposal_id as f64);
            DriverMetrics::event_derived_blocks_total().inc_by(outcomes.len() as u64);
        }
        Ok(completed)
    }

    /// Construct a new event syncer from the provided configuration and RPC client.
    #[instrument(skip(cfg, rpc))]
    pub async fn new(cfg: &DriverConfig, rpc: Client) -> Result<Self, SyncError> {
        Self::new_with_checkpoint_resume_head(cfg, rpc, Arc::new(CheckpointResumeHead::default()))
            .await
    }

    /// Construct a new event syncer with shared checkpoint resume-head state.
    #[instrument(skip(cfg, rpc, checkpoint_resume_head))]
    pub(crate) async fn new_with_checkpoint_resume_head(
        cfg: &DriverConfig,
        rpc: Client,
        checkpoint_resume_head: Arc<CheckpointResumeHead>,
    ) -> Result<Self, SyncError> {
        let blob_source = Arc::new(
            BlobDataSource::new(
                Some(cfg.l1_beacon_endpoint.clone()),
                cfg.blob_server_endpoint.clone(),
                false,
            )
            .await
            .map_err(|err| SyncError::Other(err.into()))?,
        );
        let (preconf_tx, preconf_rx) = if cfg.preconfirmation_enabled {
            let (tx, rx) = mpsc::channel(PRECONF_CHANNEL_CAPACITY);
            (Some(tx), Some(rx))
        } else {
            (None, None)
        };
        DriverMetrics::event_last_canonical_block_number().set(0.0);
        Ok(Self {
            rpc,
            cfg: cfg.clone(),
            checkpoint_resume_head,
            blob_source,
            preconf_tx,
            preconf_rx: Mutex::new(preconf_rx),
            preconf_ingress_ready: Arc::new(AtomicBool::new(false)),
            preconf_ingress_notify: Arc::new(Notify::new()),
        })
    }

    /// Return strict confirmed-sync state from on-chain core state and custom execution tables.
    ///
    /// Readiness is strict and fail-closed:
    /// - target id is `nextProposalId.saturating_sub(1)`
    /// - `target == 0` is ready
    /// - otherwise readiness requires both:
    ///   - `last_block_id_by_batch_id(target)` exists
    ///   - `head_l1_origin` exists and `head >= target_block`
    pub async fn confirmed_sync_snapshot(&self) -> Result<ConfirmedSyncSnapshot, SyncError> {
        let core_state = self
            .rpc
            .shasta
            .inbox
            .getCoreState()
            .call()
            .await
            .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?;
        let target_proposal_id = core_state.nextProposalId.to::<u64>().saturating_sub(1);
        build_confirmed_sync_snapshot(
            target_proposal_id,
            |target| async move {
                Ok(self
                    .rpc
                    .last_block_id_by_batch_id(U256::from(target))
                    .await?
                    .map(|block_id| block_id.to::<u64>()))
            },
            || async {
                Ok(self.rpc.head_l1_origin().await?.map(|origin| origin.block_id.to::<u64>()))
            },
        )
        .await
    }

    /// Wait until strict preconfirmation ingress gating is satisfied and ingress accepts
    /// submissions.
    ///
    /// Readiness means:
    /// - event scanner has switched to live mode
    /// - confirmed-sync readiness check has passed against core state and custom tables
    /// - ingress loop is running
    pub async fn wait_preconf_ingress_ready(&self) -> Result<(), DriverError> {
        self.preconf_tx.as_ref().ok_or(DriverError::PreconfirmationDisabled)?;
        loop {
            let notified = self.preconf_ingress_notify.notified();
            if self.preconf_ingress_ready.load(Ordering::Acquire) {
                return Ok(());
            }
            notified.await;
        }
    }

    /// Returns whether preconfirmation ingress is currently ready.
    ///
    /// This mirrors the internal readiness signal used by the strict ingress gate.
    pub fn is_preconf_ingress_ready(&self) -> bool {
        self.preconf_ingress_ready.load(Ordering::Acquire)
    }

    /// Submit a preconfirmation payload and await the processing result.
    pub async fn submit_preconfirmation_payload(
        &self,
        payload: PreconfPayload,
    ) -> Result<PreconfSubmissionOutcome, DriverError> {
        self.submit_preconfirmation_payload_with_timeout(
            payload,
            PRECONFIRMATION_PAYLOAD_SUBMIT_TIMEOUT,
        )
        .await
    }

    /// Submit a preconfirmation payload with a caller-provided timeout for enqueue + response.
    pub async fn submit_preconfirmation_payload_with_timeout(
        &self,
        payload: PreconfPayload,
        timeout_duration: Duration,
    ) -> Result<PreconfSubmissionOutcome, DriverError> {
        let tx = self.preconf_tx.as_ref().ok_or(DriverError::PreconfirmationDisabled)?;

        // Reject early if strict ingress gating is not satisfied yet.
        if !self.preconf_ingress_ready.load(Ordering::Acquire) {
            return Err(DriverError::PreconfIngressNotReady);
        }

        // Best-effort duplicate fast path outside the serialized loop: the returned outcome
        // carries the exact hash this check observed, so it stays self-consistent even if a
        // sibling becomes canonical afterwards.
        let materialized_block_hash =
            materialized_preconfirmation_block_hash(&self.rpc, &payload).await?;
        if let Some(block_hash) = materialized_block_hash {
            debug!(
                block_number = payload.block_number(),
                build_payload_args_id = %PayloadId::new(payload.payload().l1_origin.build_payload_args_id),
                %block_hash,
                "preconfirmation payload is already materialized"
            );
        }

        let block_number = payload.block_number();
        // On genesis chains head_l1_origin is not yet written; default to 0 so
        // the staleness check passes for any block_number >= 1.
        let head_l1_origin_block_id = match self.rpc.head_l1_origin().await? {
            Some(origin) => origin.block_id.to::<u64>(),
            None => 0,
        };
        if is_stale_preconf(block_number, head_l1_origin_block_id) {
            DriverMetrics::preconf_stale_dropped_total().inc();
            DriverMetrics::preconf_stale_dropped_before_enqueue_total().inc();
            warn!(
                block_number,
                head_l1_origin_block_id, "dropping stale preconfirmation payload before enqueue"
            );
            return Ok(PreconfSubmissionOutcome::Stale);
        }
        if let Some(block_hash) = materialized_block_hash {
            return Ok(PreconfSubmissionOutcome::AlreadyMaterialized { block_hash });
        }

        debug!(block_number, "submitting preconfirmation payload to queue");

        // Create oneshot channel for receiving the processing result.
        let (resp_tx, resp_rx) = oneshot::channel();
        // Enqueue the preconfirmation job with timeout.
        let enqueue_result = timeout(
            timeout_duration,
            tx.send(PreconfJob { payload: Arc::new(payload), respond_to: resp_tx }),
        )
        .await;

        match enqueue_result {
            Err(_) => {
                DriverMetrics::preconf_enqueue_timeouts_total().inc();
                error!(
                    block_number,
                    timeout_ms = timeout_duration.as_millis() as u64,
                    "preconfirmation enqueue timed out"
                );
                return Err(DriverError::PreconfEnqueueTimeout { waited: timeout_duration });
            }
            Ok(Err(err)) => {
                DriverMetrics::preconf_enqueue_failures_total().inc();
                error!(block_number, ?err, "preconfirmation enqueue failed");
                return Err(DriverError::PreconfEnqueueFailed(err.to_string()));
            }
            Ok(Ok(())) => {
                debug!(block_number, "preconfirmation payload enqueued successfully");
            }
        }

        // Await the processing result with timeout.
        let response_result = timeout(timeout_duration, resp_rx).await;

        let outcome = match response_result {
            Err(_) => {
                DriverMetrics::preconf_response_timeouts_total().inc();
                error!(
                    block_number,
                    timeout_ms = timeout_duration.as_millis() as u64,
                    "preconfirmation response timed out"
                );
                return Err(DriverError::PreconfResponseTimeout { waited: timeout_duration });
            }
            Ok(Err(err)) => {
                DriverMetrics::preconf_response_dropped_total().inc();
                error!(block_number, ?err, "preconfirmation response channel closed");
                return Err(DriverError::PreconfResponseDropped { recv_error: err });
            }
            Ok(Ok(inner_result)) => {
                if let Err(ref err) = inner_result {
                    warn!(block_number, ?err, "preconfirmation processing returned error");
                }
                inner_result?
            }
        };

        debug!(block_number, ?outcome, "preconfirmation payload processed successfully");
        Ok(outcome)
    }

    /// Resolve the L2 execution block used as event-sync resume source.
    ///
    /// Important safety behavior:
    /// - If checkpoint mode is enabled, we require the exact checkpoint head that beacon sync
    ///   finished at. This avoids trusting stale local origin pointers.
    /// - Without checkpoint mode, we prefer local `head_l1_origin`. If missing on fresh genesis
    ///   chains (where local head is block 0), we fallback to resume from block 0. Otherwise we
    ///   fail fast instead of deriving proposal IDs from `Latest`, which may include local
    ///   preconfirmation-only blocks that were never event-confirmed.
    #[instrument(skip(self), level = "debug")]
    async fn resume_head_block_number(&self) -> Result<u64, SyncError> {
        let checkpoint_configured = self.cfg.l2_checkpoint_url.is_some();
        let (head_l1_origin_block_id, rpc_l2_block_number) = if checkpoint_configured {
            (None, None)
        } else {
            let head_l1_origin_block_id =
                self.rpc.head_l1_origin().await?.map(|origin| origin.block_id.to::<u64>());
            // Tolerate transient eth_blockNumber failures when we already have a safe
            // head_l1_origin to resume from; otherwise the error must propagate because we need
            // the RPC head to distinguish genesis fallback from a missing resume source.
            let rpc_l2_block_number = match self.rpc.l2_provider.get_block_number().await {
                Ok(block_number) => Some(block_number),
                Err(err) if head_l1_origin_block_id.is_some() => {
                    warn!(
                        head_l1_origin_block_id,
                        %err,
                        "failed to fetch rpc L2 block number; falling back to local head_l1_origin",
                    );
                    None
                }
                Err(err) => return Err(SyncError::Rpc(RpcClientError::Provider(err.to_string()))),
            };
            (head_l1_origin_block_id, rpc_l2_block_number)
        };

        let (resume_head_block_number, source) = resolve_resume_head_block_number(
            checkpoint_configured,
            self.checkpoint_resume_head.get(),
            head_l1_origin_block_id,
            rpc_l2_block_number,
        )?;

        info!(
            resume_head_block_number,
            head_l1_origin_block_id, rpc_l2_block_number, source, "resolved event resume source",
        );

        Ok(resume_head_block_number)
    }

    /// Resolve the L1 block a reconnecting event scanner restarts from.
    ///
    /// Only the finalized header is read: reconnect needs its height, not finalized state, so a
    /// historical-state gap cannot stall it. RPC failures (e.g. the L1 node restarting) are
    /// retried with the scanner reconnect backoff instead of rewinding to the startup anchor,
    /// which can be days behind and would replay every proposal since startup with
    /// preconfirmation ingress closed. The scanner cannot start without L1 either, so waiting
    /// adds no new stall.
    ///
    /// `l1_finality_seen` records whether this L1 has reported a finalized block before. Only
    /// while it is `false` (a chain that has not finalized yet) does a missing finalized block
    /// fall back to the startup anchor. After finality has been seen, a missing finalized block
    /// is transient (geth drops the marker while repairing its head after an unclean restart),
    /// so it is retried like any other failure.
    #[instrument(skip(self, l1_finality_seen), level = "debug")]
    async fn reconnect_start_block(
        &self,
        last_seen_l1_block_number: u64,
        startup_anchor_block_number: u64,
        l1_finality_seen: &mut bool,
    ) -> u64 {
        let mut attempt = 0u32;
        loop {
            let lookup_error =
                match self.rpc.l1_provider.get_block_by_number(BlockNumberOrTag::Finalized).await {
                    Ok(Some(block)) => {
                        *l1_finality_seen = true;
                        return resolve_reconnect_start_block(
                            last_seen_l1_block_number,
                            Some(block.header.number),
                            startup_anchor_block_number,
                        );
                    }
                    // Geth reports a missing finalized block as an error; reth returns `null`.
                    Ok(None) => None,
                    Err(err)
                        if err.as_error_resp().is_some_and(|payload| {
                            is_finalized_block_not_found(payload.code, payload.message.as_ref())
                        }) =>
                    {
                        None
                    }
                    Err(err) => Some(err),
                };

            let delay = scanner_reconnect_delay(self.cfg.retry_interval, attempt);
            match lookup_error {
                None if !*l1_finality_seen => {
                    info!(
                        fallback_start_block = startup_anchor_block_number,
                        "L1 has not finalized any block yet; rewinding reconnect to startup anchor"
                    );
                    return resolve_reconnect_start_block(
                        last_seen_l1_block_number,
                        None,
                        startup_anchor_block_number,
                    );
                }
                None => warn!(
                    attempt,
                    retry_after_secs = delay.as_secs_f64(),
                    "L1 stopped reporting a finalized block after reporting one; retrying \
                     reconnect anchor"
                ),
                Some(err) => warn!(
                    error = %err,
                    attempt,
                    retry_after_secs = delay.as_secs_f64(),
                    "failed to resolve finalized reconnect anchor; retrying"
                ),
            }
            DriverMetrics::event_sync_reconnect_anchor_retries_total().inc();
            sleep(delay).await;
            attempt = attempt.saturating_add(1);
        }
    }

    /// Try to resolve finalized L1 block metadata and finalized-safe proposal ID.
    ///
    /// Returns `None` when the L1 chain has not yet finalized (e.g. fresh devnets), and surfaces a
    /// recognized historical-state gap so each caller can apply the retry policy appropriate to
    /// its lifecycle phase.
    #[instrument(skip(self), level = "debug")]
    async fn try_finalized_l1_snapshot(&self) -> Result<Option<FinalizedL1Snapshot>, SyncError> {
        let finalized_block =
            match self.rpc.l1_provider.get_block_by_number(BlockNumberOrTag::Finalized).await {
                Ok(block) => block,
                // Geth returns JSON-RPC error -32000 "finalized block not found" on fresh
                // devnets before the beacon chain has finalized its first block. Reth represents
                // the same state as a successful `null` block response handled below.
                Err(err)
                    if err.as_error_resp().is_some_and(|payload| {
                        is_finalized_block_not_found(payload.code, payload.message.as_ref())
                    }) =>
                {
                    return Ok(None);
                }
                Err(err) => return Err(SyncError::Rpc(RpcClientError::Provider(err.to_string()))),
            };

        let Some(finalized_block) = finalized_block else {
            return Ok(None);
        };

        let block_hash = finalized_block.header.hash;
        let block_number = finalized_block.header.number;
        let core_state = match self
            .rpc
            .shasta
            .inbox
            .getCoreState()
            .block(BlockId::Hash(RpcBlockHash { block_hash, require_canonical: Some(false) }))
            .call()
            .await
        {
            Ok(core_state) => core_state,
            Err(err) => {
                if let Some((_, message)) = contract_rpc_error(&err)
                    .filter(|(code, message)| is_historical_state_unavailable(*code, message))
                {
                    return Err(SyncError::HistoricalStateUnavailable {
                        message: message.to_owned(),
                    });
                }
                return Err(SyncError::Rpc(RpcClientError::Provider(err.to_string())));
            }
        };
        let finalized_safe_proposal_id = core_state.nextProposalId.to::<u64>().saturating_sub(1);

        Ok(Some(FinalizedL1Snapshot { block_number, block_hash, finalized_safe_proposal_id }))
    }

    /// Resolve the finalized snapshot used for initial event-sync bootstrap.
    ///
    /// Startup must remain finalized-safe, so a recognized temporary state gap retries a freshly
    /// resolved finalized header instead of substituting a latest-state boundary.
    async fn finalized_l1_snapshot(&self) -> Result<Option<FinalizedL1Snapshot>, SyncError> {
        loop {
            match self.try_finalized_l1_snapshot().await {
                Err(err @ SyncError::HistoricalStateUnavailable { .. }) => {
                    DriverMetrics::event_sync_finalized_state_unavailable_total().inc();
                    warn!(
                        error = %err,
                        retry_after_secs = self.cfg.retry_interval.as_secs_f64(),
                        "finalized L1 state is temporarily unavailable; retrying"
                    );
                    sleep(self.cfg.retry_interval).await;
                }
                result => return result,
            }
        }
    }

    /// Determine the L1 block height used to resume event consumption after beacon sync.
    #[instrument(skip(self), level = "debug")]
    async fn event_stream_start_block(&self) -> Result<EventStreamStartPoint, SyncError> {
        let resume_head_block_number = self.resume_head_block_number().await?;
        let resume_head_block = self
            .rpc
            .l2_provider
            .get_block_by_number(BlockNumberOrTag::Number(resume_head_block_number))
            .full()
            .await
            .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?
            .ok_or(SyncError::MissingExecutionBlock { number: resume_head_block_number })?
            .map_transactions(|tx: RpcTransaction| tx.into());

        let anchor_address = *self.rpc.shasta.anchor.address();
        let resume_proposal_id = decode_anchor_proposal_id(&resume_head_block)?;

        // Try to get finalized snapshot. When unavailable, replay proposal zero from the inbox
        // activation block, which is safe because derivation is idempotent.
        let finalized_snapshot = self.finalized_l1_snapshot().await?;

        let (target_proposal_id, finalized_safe_proposal_id) =
            resolve_target_with_optional_finalization(
                resume_proposal_id,
                finalized_snapshot.as_ref().map(|s| s.finalized_safe_proposal_id),
            );
        let (finalized_block_number, finalized_block_hash) =
            if let Some(snapshot) = finalized_snapshot {
                (Some(snapshot.block_number), Some(snapshot.block_hash))
            } else {
                (None, None)
            };

        info!(
            resume_proposal_id,
            finalized_safe_proposal_id,
            finalized_block_number,
            finalized_block_hash = ?finalized_block_hash,
            target_proposal_id,
            resume_hash = ?resume_head_block.hash(),
            resume_number = resume_head_block.number(),
            "selected finalized-bounded proposal id from resume-source anchor metadata",
        );
        // Batch zero is the genesis boundary: the engine has no mapping for it and looking it up
        // would trigger a full backward chain scan, so route it through the fallback arms below.
        let target_block_number = if target_proposal_id == 0 {
            None
        } else {
            self.rpc
                .last_block_id_by_batch_id(U256::from(target_proposal_id))
                .await
                .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?
                .map(|block_number| block_number.to::<u64>())
        };

        let (target_block, bootstrap_confirmed_tip) = match target_block_number {
            // The mapped target block usually is the resume head itself; skip the refetch.
            Some(block_number) if block_number == resume_head_block.header.number => {
                (resume_head_block, block_number)
            }
            Some(block_number) => {
                let block = self
                    .rpc
                    .l2_provider
                    .get_block_by_number(BlockNumberOrTag::Number(block_number))
                    .full()
                    .await
                    .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?
                    .ok_or(SyncError::MissingExecutionBlock { number: block_number })?
                    .map_transactions(|tx: RpcTransaction| tx.into());
                (block, block_number)
            }
            None => {
                match resolve_missing_batch_mapping_fallback(target_proposal_id, resume_proposal_id)
                {
                    MissingBatchMappingFallback::UseResumeHead => {
                        if target_proposal_id == 0 {
                            info!(
                                resume_number = resume_head_block.header.number,
                                "bootstrapping event sync from the genesis resume head",
                            );
                        } else {
                            warn!(
                                target_proposal_id,
                                resume_number = resume_head_block.header.number,
                                "batch mapping unavailable for resume-head proposal; extracting \
                                 anchor from the resume head block",
                            );
                        }
                        let resume_number = resume_head_block.header.number;
                        (resume_head_block, resume_number)
                    }
                    MissingBatchMappingFallback::ReplayFromActivation => {
                        let anchor_block_number = self.activation_block_number().await?;
                        if target_proposal_id == 0 {
                            info!(
                                resume_proposal_id,
                                anchor_block_number,
                                "no finalized proposal to resume from; replaying derivation from \
                                 the activation block",
                            );
                        } else {
                            warn!(
                                target_proposal_id,
                                resume_proposal_id,
                                anchor_block_number,
                                "batch mapping unavailable for finalized-bounded target; replaying \
                                 derivation from the activation block",
                            );
                        }
                        return Ok(EventStreamStartPoint {
                            anchor_block_number,
                            initial_proposal_id: 0,
                            bootstrap_confirmed_tip: 0,
                            l1_finality_seen: finalized_block_number.is_some(),
                        });
                    }
                }
            }
        };

        let anchor_block_number =
            self.decode_anchor_block_number(&target_block, anchor_address).await?;
        info!(
            anchor_block_number,
            target_hash = ?target_block.hash(),
            target_number = target_block.number(),
            target_proposal_id,
            "derived anchor block number from target block",
        );
        Ok(EventStreamStartPoint {
            anchor_block_number,
            initial_proposal_id: target_proposal_id,
            bootstrap_confirmed_tip,
            l1_finality_seen: finalized_block_number.is_some(),
        })
    }
}

impl EventSyncer {
    /// Preserve same-branch resume, or bound stale-origin recovery by finalized proof history.
    /// Without a local proof block, walk backward to a locally derived canonical L1 prefix.
    async fn handoff_replay_start(
        &self,
        fork_timestamp: u64,
    ) -> Result<HandoffReplayStart, SyncError> {
        let Some(finalized) = self.finalized_l1_snapshot().await? else {
            return Ok(HandoffReplayStart {
                start: EventStreamStartPoint {
                    anchor_block_number: self.activation_block_number().await?,
                    initial_proposal_id: 0,
                    bootstrap_confirmed_tip: 0,
                    l1_finality_seen: false,
                },
                parent: None,
            });
        };
        let head_origin = self.rpc.head_l1_origin().await?;
        if let Some(origin) = &head_origin &&
            let (Some(height), Some(hash)) = (origin.l1_block_height, origin.l1_block_hash) &&
            let Ok(height) = u64::try_from(height)
        {
            let canonical = self
                .rpc
                .l1_provider
                .get_block_by_number(BlockNumberOrTag::Number(height))
                .await
                .map_err(RpcClientError::from)?;
            if canonical.is_some_and(|block| block.header.hash == hash) {
                let local_head =
                    self.rpc.l2_provider.get_block_number().await.map_err(RpcClientError::from)?;
                let resume_height =
                    u64::try_from(origin.block_id).unwrap_or(local_head).min(local_head);
                // A build FCU can persist N before block N is imported. Resolve an actual
                // canonical block directly, never the ahead-of-import batch mapping.
                if let Some(block) = self
                    .rpc
                    .l2_provider
                    .get_block_by_number(BlockNumberOrTag::Number(resume_height))
                    .full()
                    .await
                    .map_err(RpcClientError::from)?
                {
                    let block = block.map_transactions(|tx: RpcTransaction| tx.into());
                    if block.header.number != resume_height ||
                        block.header.inner.hash_slow() != block.header.hash
                    {
                        return Err(SyncError::InvalidEtnaHandoff(
                            "canonical resume header is internally inconsistent",
                        ));
                    }
                    if resume_height == 0 || block.header.extra_data.len() == 7 {
                        let proposal_id = decode_anchor_proposal_id(&block)?;
                        if proposal_id <= finalized.finalized_safe_proposal_id {
                            return Ok(HandoffReplayStart {
                                start: EventStreamStartPoint {
                                    anchor_block_number: self
                                        .decode_anchor_block_number(
                                            &block,
                                            *self.rpc.shasta.anchor.address(),
                                        )
                                        .await?,
                                    initial_proposal_id: proposal_id,
                                    bootstrap_confirmed_tip: resume_height,
                                    l1_finality_seen: true,
                                },
                                parent: None,
                            });
                        }
                    }
                }
            }
        }
        let core = self
            .rpc
            .shasta
            .inbox
            .getCoreState()
            .block(BlockId::Hash(RpcBlockHash {
                block_hash: finalized.block_hash,
                require_canonical: Some(true),
            }))
            .call()
            .await
            .map_err(RpcClientError::from)?;
        let proof_id = core.lastFinalizedProposalId.to::<u64>();
        if proof_id < finalized.finalized_safe_proposal_id &&
            !core.lastFinalizedBlockHash.is_zero() &&
            let Some(block) = self
                .rpc
                .l2_provider
                .get_block_by_hash(core.lastFinalizedBlockHash)
                .full()
                .await
                .map_err(RpcClientError::from)?
        {
            let block = block.map_transactions(|tx: RpcTransaction| tx.into());
            if block.header.hash != core.lastFinalizedBlockHash ||
                block.header.inner.hash_slow() != core.lastFinalizedBlockHash ||
                block.header.timestamp >= fork_timestamp ||
                (proof_id != 0 &&
                    (block.header.extra_data.len() != 7 ||
                        alethia_reth_primitives::decode_shasta_proposal_id(
                            &block.header.extra_data,
                        ) != Some(proof_id)))
            {
                return Err(SyncError::InvalidEtnaHandoff(
                    "local proof checkpoint contradicts finalized Inbox history",
                ));
            }
            let anchor_block_number =
                self.decode_anchor_block_number(&block, *self.rpc.shasta.anchor.address()).await?;
            let height = block.header.number;
            return Ok(HandoffReplayStart {
                start: EventStreamStartPoint {
                    anchor_block_number,
                    initial_proposal_id: proof_id.saturating_add(1),
                    bootstrap_confirmed_tip: height,
                    l1_finality_seen: true,
                },
                parent: Some(ReplayParent { proposal_id: proof_id, block }),
            });
        }
        let local_head =
            self.rpc.l2_provider.get_block_number().await.map_err(RpcClientError::from)?;
        let mut height = head_origin
            .as_ref()
            .and_then(|origin| u64::try_from(origin.block_id).ok())
            .map_or(local_head, |height| height.min(local_head));
        // Cache source canonicality while walking blocks from the same proposal. This path is
        // only used for stale/missing origins; normal startup never scans historical EL blocks.
        let mut source_canonicality = std::collections::HashMap::new();
        while height != 0 {
            if let Some(origin) = self.rpc.l1_origin_by_id(U256::from(height)).await? &&
                let (Some(number), Some(hash)) = (origin.l1_block_height, origin.l1_block_hash) &&
                let Ok(number) = u64::try_from(number)
            {
                let canonical = if let Some(canonical) = source_canonicality.get(&(number, hash)) {
                    *canonical
                } else {
                    let canonical = self
                        .rpc
                        .l1_provider
                        .get_block_by_number(BlockNumberOrTag::Number(number))
                        .await
                        .map_err(RpcClientError::from)?
                        .is_some_and(|block| block.header.hash == hash);
                    source_canonicality.insert((number, hash), canonical);
                    canonical
                };
                if canonical &&
                    number <= finalized.block_number &&
                    let Some(block) = self
                        .rpc
                        .l2_provider
                        .get_block_by_number(BlockNumberOrTag::Number(height))
                        .full()
                        .await
                        .map_err(RpcClientError::from)?
                {
                    let block = block.map_transactions(|tx: RpcTransaction| tx.into());
                    if block.header.hash == origin.l2_block_hash &&
                        block.header.inner.hash_slow() == block.header.hash &&
                        block.header.extra_data.len() == 7
                    {
                        let proposal_id = decode_anchor_proposal_id(&block)?;
                        return Ok(HandoffReplayStart {
                            start: EventStreamStartPoint {
                                anchor_block_number: self
                                    .decode_anchor_block_number(
                                        &block,
                                        *self.rpc.shasta.anchor.address(),
                                    )
                                    .await?,
                                initial_proposal_id: proposal_id,
                                bootstrap_confirmed_tip: height,
                                l1_finality_seen: true,
                            },
                            parent: None,
                        });
                    }
                }
            }
            height -= 1;
        }
        Ok(HandoffReplayStart {
            start: EventStreamStartPoint {
                anchor_block_number: self.activation_block_number().await?,
                initial_proposal_id: 0,
                bootstrap_confirmed_tip: 0,
                l1_finality_seen: true,
            },
            parent: None,
        })
    }

    /// Resolve the activation block number by converting the inbox activation timestamp through
    /// the beacon endpoint.
    async fn activation_block_number(&self) -> Result<u64, SyncError> {
        let activation_time = self
            .rpc
            .shasta
            .inbox
            .activationTimestamp()
            .call()
            .await
            .map_err(|err| SyncError::Rpc(RpcClientError::Provider(err.to_string())))?
            .to::<u64>();

        if activation_time == 0 {
            return Ok(0);
        }

        let block_number = self
            .blob_source
            .execution_block_number_by_timestamp(activation_time)
            .await
            .map_err(|err| SyncError::Other(err.into()))?;
        info!(
            activation_time,
            activation_block_number = block_number,
            "resolved activation timestamp to L1 block number via beacon"
        );
        Ok(block_number)
    }

    /// Parse the first transaction in `block` and recover the anchor block number from the
    /// `anchorV4` calldata emitted by the goldentouch transaction. Falls back to the activation
    /// block number when inspecting the genesis block.
    async fn decode_anchor_block_number(
        &self,
        block: &RpcBlock<TxEnvelope>,
        anchor_address: Address,
    ) -> Result<u64, SyncError> {
        if block.header.number == 0 {
            return self.activation_block_number().await;
        }
        Ok(decode_anchor_call(block, anchor_address)?._checkpoint.blockNumber.to::<u64>())
    }
}

/// Recover the proposal id from header extra data.
/// Byte layout: basefeeSharingPctg (byte 0), proposalId uint48 (bytes 1..6, big-endian).
fn decode_anchor_proposal_id(block: &RpcBlock<TxEnvelope>) -> Result<u64, SyncError> {
    if block.header.number == 0 {
        return Ok(0);
    }
    let extra_data = block.header.extra_data.as_ref();
    if extra_data.len() < 7 {
        return Err(SyncError::MissingAnchorTransaction {
            block_number: block.header.number,
            reason: "extra_data too short for proposal id",
        });
    }
    let mut buf = [0u8; 8];
    // Zero-pad the upper two bytes so the uint48 (bytes 1..6) becomes a big-endian u64.
    buf[2..8].copy_from_slice(&extra_data[1..7]);
    Ok(u64::from_be_bytes(buf))
}

/// Parse the first transaction in `block` and recover the `anchorV4` call data.
fn decode_anchor_call(
    block: &RpcBlock<TxEnvelope>,
    anchor_address: Address,
) -> Result<anchorV4Call, SyncError> {
    let block_number = block.header.number;
    let missing =
        |reason: &'static str| SyncError::MissingAnchorTransaction { block_number, reason };

    let input = crate::anchor_tx::first_anchor_tx_input(block, anchor_address).map_err(missing)?;
    anchorV4Call::abi_decode(input).map_err(|_| missing("failed to decode anchorV4 calldata"))
}

#[async_trait::async_trait]
impl SyncStage for EventSyncer {
    /// Follow Unzen proposals indefinitely with the configured ingress mode.
    async fn run(&self) -> Result<(), SyncError> {
        self.run_inner(None, None).await.map(|_| ())
    }
}

impl EventSyncer {
    /// Wait for a finalized closing Inbox snapshot and return its confirmed canonical L2 origin.
    /// The caller constructs this syncer with preconfirmation ingress disabled.
    pub(crate) async fn run_until_etna(
        &self,
        fork_timestamp: u64,
        receipt_path: &Path,
    ) -> Result<UnzenOrigin, SyncError> {
        if self.cfg.preconfirmation_enabled {
            return Err(SyncError::Other(anyhow!(
                "Etna handoff requires disabled preconfirmation ingress"
            )));
        }
        self.run_inner(Some(fork_timestamp), Some(receipt_path)).await?.ok_or_else(|| {
            SyncError::Other(anyhow!("Unzen event loop ended without a closed origin"))
        })
    }

    /// Run one serial event loop, optionally polling finalized closure between proposal batches.
    #[instrument(skip(self), name = "event_syncer_run")]
    async fn run_inner(
        &self,
        fork_timestamp: Option<u64>,
        receipt_path: Option<&Path>,
    ) -> Result<Option<UnzenOrigin>, SyncError> {
        let mut completed = None;
        let replay = if let Some(fork_timestamp) = fork_timestamp {
            self.handoff_replay_start(fork_timestamp).await?
        } else {
            HandoffReplayStart { start: self.event_stream_start_block().await?, parent: None }
        };
        let start_point = replay.start;
        let anchor_block_number = start_point.anchor_block_number;
        let initial_proposal_id = start_point.initial_proposal_id;
        let start_tag = BlockNumberOrTag::Number(anchor_block_number);

        DriverMetrics::event_last_canonical_proposal_id().set(initial_proposal_id as f64);
        DriverMetrics::event_last_canonical_block_number()
            .set(start_point.bootstrap_confirmed_tip as f64);
        info!(
            initial_proposal_id,
            bootstrap_confirmed_tip = start_point.bootstrap_confirmed_tip,
            "bootstrapped event sync state from finalized-bounded resume target",
        );

        info!(start_tag = ?start_tag, "starting shasta event processing from L1 block");

        let derivation_pipeline = ShastaDerivationPipeline::new(
            self.rpc.clone(),
            self.blob_source.clone(),
            U256::from(initial_proposal_id),
        )
        .await?
        .with_replay_parent(replay.parent);
        let derivation = Arc::new(derivation_pipeline);
        let router = self.build_router(derivation.clone());

        let mut reconnect_start_tag = start_tag;
        let startup_anchor_block_number = anchor_block_number;
        let mut l1_finality_seen = start_point.l1_finality_seen;

        // Strict gate state for starting preconfirmation ingress.
        let mut preconf_ingress_spawned = false;
        let mut scanner_started_once = false;
        // Keep successful proposal identities across scanner generations. A reconnect rewinds
        // to a safe overlap, but exact replayed logs do not need another blob fetch and full
        // derivation. Changed log identities still take the event reorg path, which is separate
        // from preconfirmation branch handling and never lets a preconfirmation reorg an
        // event-confirmed block.
        let mut processed_proposal_logs = ProcessedProposalLogCache::default();
        // Retain reconnect failures until a generation processes successful live activity. Merely
        // receiving `SwitchingToLive` is insufficient because event-scanner emits it before the
        // first live `eth_getLogs` request.
        let mut scanner_reconnect_state = ScannerReconnectState::default();

        loop {
            // Every reconnect re-enters historical sync with a fresh scanner, so the previous
            // generation's live state must not leak forward: (re)opening ingress requires a
            // fresh `SwitchingToLive` from the scanner actually streaming plus a passed
            // confirmed-sync probe; a live scanner alone never opens ingress.
            scanner_reconnect_state.begin_generation();
            let mut scanner = match self
                .cfg
                .client
                .l1_provider_source
                .to_event_scanner_from_tag(reconnect_start_tag)
                .await
            {
                Ok(scanner) => scanner,
                Err(err) => {
                    let err =
                        super::retryable_after_first_success(scanner_started_once, err.to_string())
                            .map_err(SyncError::EventScannerInit)?;
                    let delay = scanner_reconnect_state.next_delay(self.cfg.retry_interval);
                    warn!(
                        error = %err,
                        start_tag = ?reconnect_start_tag,
                        retry_after_secs = delay.as_secs_f64(),
                        "failed to initialize event scanner; retrying"
                    );
                    sleep(delay).await;
                    continue;
                }
            };
            let filter = EventFilter::new()
                .contract_address(self.cfg.client.inbox_address)
                .event(Proposed::SIGNATURE);
            let subscription = scanner.subscribe(filter);
            let proof = match scanner.start().await {
                Ok(proof) => {
                    scanner_started_once = true;
                    proof
                }
                Err(err) => {
                    let err =
                        super::retryable_after_first_success(scanner_started_once, err.to_string())
                            .map_err(SyncError::EventScannerInit)?;
                    let delay = scanner_reconnect_state.next_delay(self.cfg.retry_interval);
                    warn!(
                        error = %err,
                        start_tag = ?reconnect_start_tag,
                        retry_after_secs = delay.as_secs_f64(),
                        "failed to start event scanner; retrying"
                    );
                    sleep(delay).await;
                    continue;
                }
            };
            let mut stream = subscription.stream(&proof);

            info!(
                start_tag = ?reconnect_start_tag,
                "event scanner started; listening for inbox proposals"
            );

            let mut last_seen_l1_block_number = None;
            // Retry ingress reopening on a timer as well as on stream items: on a quiet inbox
            // the stream yields nothing (see `CONFIRMED_SYNC_PROBE_RETRY_INTERVAL`), so a
            // transiently failed probe must not have to wait for the next proposal event.
            let mut probe_retry = interval(CONFIRMED_SYNC_PROBE_RETRY_INTERVAL);
            probe_retry.set_missed_tick_behavior(MissedTickBehavior::Skip);

            loop {
                if let (Some(fork_timestamp), Some(receipt_path)) = (fork_timestamp, receipt_path) {
                    match super::handoff::try_etna_origin(
                        &self.rpc,
                        fork_timestamp,
                        receipt_path,
                        completed.as_ref(),
                    )
                    .await
                    {
                        Ok(Some(origin)) => {
                            self.close_preconf_ingress(&router).await;
                            return Ok(Some(origin));
                        }
                        Ok(None) => {}
                        Err(
                            error @ (SyncError::InvalidEtnaHandoff(_) | SyncError::EtnaReceipt(_)),
                        ) => return Err(error),
                        Err(error) => {
                            warn!(%error, "finalized Unzen closure is unavailable; keeping Etna handoff closed")
                        }
                    }
                }
                let message = tokio::select! {
                    message = stream.next() => {
                        let Some(message) = message else {
                            break;
                        };
                        message
                    }
                    _ = probe_retry.tick(), if fork_timestamp.is_some() || should_probe_confirmed_sync(
                        self.cfg.preconfirmation_enabled,
                        preconf_ingress_spawned,
                        self.preconf_ingress_ready.load(Ordering::Acquire),
                        scanner_reconnect_state.is_live(),
                    ) => {
                        self.try_open_preconf_ingress(&router, &mut preconf_ingress_spawned)
                            .await;
                        continue;
                    }
                };
                debug!(?message, "received inbox proposal message from event scanner");
                match message {
                    Ok(ScannerMessage::Data(logs)) => {
                        if let Some(block_number) = logs.last().and_then(|log| log.block_number) {
                            last_seen_l1_block_number = Some(block_number);
                        }
                        DriverMetrics::event_scanner_batches_total().inc();
                        DriverMetrics::event_proposals_total().inc_by(logs.len() as u64);
                        let received_log_count = logs.len();
                        let logs = processed_proposal_logs.retain_unprocessed(logs);
                        let replayed_log_count = received_log_count - logs.len();
                        if replayed_log_count > 0 {
                            info!(
                                replayed_log_count,
                                "skipping exact proposal log replays after scanner reconnect"
                            );
                        }
                        let processed_logs = logs.clone();
                        if let Some(proposal) = self.process_log_batch(router.clone(), logs).await?
                        {
                            completed = Some(proposal);
                        }
                        processed_proposal_logs.record_processed(&processed_logs);
                        scanner_reconnect_state.mark_successful_batch();
                    }
                    Ok(ScannerMessage::Notification(notification)) => {
                        info!(?notification, "event scanner notification");
                        match notification {
                            Notification::SwitchingToLive => {
                                // Scanner live is necessary but not sufficient: confirmed-sync
                                // readiness must also pass before ingress
                                // opens.
                                scanner_reconnect_state.mark_switching_to_live();
                            }
                            Notification::ReorgDetected { common_ancestor } => {
                                processed_proposal_logs.invalidate_after(common_ancestor);
                                if timeout(
                                    REORG_HEAD_L1_ORIGIN_RESET_TIMEOUT,
                                    self.reset_head_l1_origin_after_reorg(common_ancestor),
                                )
                                .await
                                .is_err()
                                {
                                    warn!(
                                        common_ancestor,
                                        timeout_ms =
                                            REORG_HEAD_L1_ORIGIN_RESET_TIMEOUT.as_millis() as u64,
                                        "timed out resetting head_l1_origin after reorg"
                                    );
                                }
                            }
                            Notification::NoPastLogsFound => {}
                        }
                    }
                    Err(err) => {
                        DriverMetrics::event_scanner_errors_total().inc();
                        // Every stream error ends the generation. `Lagged` is the only
                        // non-terminal error, but its dropped ranges are never re-fetched, so
                        // continuing would silently skip proposals; all other errors halt the
                        // stream on their own, and waiting for the trailing `None` would let
                        // the probe-retry timer reopen ingress on a generation whose scanner is
                        // already dead.
                        if matches!(err, ScannerError::Lagged(_)) {
                            warn!(
                                ?err,
                                "event scanner dropped lagged block ranges; replaying from \
                                 reconnect overlap"
                            );
                        } else {
                            error!(?err, "terminal event scanner error; reconnecting");
                        }
                        break;
                    }
                }

                if should_probe_confirmed_sync(
                    self.cfg.preconfirmation_enabled,
                    preconf_ingress_spawned,
                    self.preconf_ingress_ready.load(Ordering::Acquire),
                    scanner_reconnect_state.is_live(),
                ) {
                    self.try_open_preconf_ingress(&router, &mut preconf_ingress_spawned).await;
                }
            }

            // A dropped scanner forces a historical replay window again, so close ingress until
            // the next live scanner transition and confirmed-sync probe re-open it.
            self.close_preconf_ingress(&router).await;

            if let Some(block_number) = last_seen_l1_block_number {
                reconnect_start_tag = BlockNumberOrTag::Number(
                    self.reconnect_start_block(
                        block_number,
                        startup_anchor_block_number,
                        &mut l1_finality_seen,
                    )
                    .await,
                );
            }
            let delay = scanner_reconnect_state.next_delay(self.cfg.retry_interval);
            warn!(
                start_tag = ?reconnect_start_tag,
                retry_after_secs = delay.as_secs_f64(),
                "event scanner stream ended; reconnecting"
            );
            sleep(delay).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{
        path::PathBuf,
        sync::{Arc as StdArc, Mutex},
        task::{Context, Poll},
        time::Duration,
    };

    use super::*;
    use alethia_reth_primitives::payload::attributes::RpcL1Origin;
    use alloy::{
        primitives::{Address, B256, Bytes, FixedBytes, U256, aliases::U48},
        transports::http::reqwest::Url,
    };
    use alloy_json_rpc::{RequestPacket, ResponsePacket};
    use alloy_provider::ProviderBuilder;
    use alloy_rpc_client::RpcClient;
    use alloy_transport::{
        TransportError, TransportFut,
        mock::{Asserter, MockTransport},
    };
    use bindings::inbox::{
        IInbox::CoreState,
        Inbox::{InboxInstance, getCoreStateCall},
    };
    use rpc::{SubscriptionSource, blob::BlobDataSource, client::ClientConfig};
    use tower::Service;

    use crate::{
        production::{BlockProductionPath, ProductionRouter},
        test_support::{
            MockProductionPath, mock_client_with_asserters, mock_client_with_l1_asserter,
            sample_derivation_source, sample_engine_outcome, sample_payload,
        },
    };

    fn push_geth_server_error(asserter: &Asserter, message: &str) {
        asserter.push_failure(alloy_json_rpc::ErrorPayload {
            code: -32000,
            message: message.to_owned().into(),
            data: None,
        });
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    struct RecordedRpcRequest {
        method: String,
        params: Option<String>,
    }

    #[derive(Debug, Clone)]
    struct RecordingTransport {
        inner: MockTransport,
        requests: StdArc<Mutex<Vec<RecordedRpcRequest>>>,
    }

    impl Service<RequestPacket> for RecordingTransport {
        type Response = ResponsePacket;
        type Error = TransportError;
        type Future = TransportFut<'static>;

        fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
            Poll::Ready(Ok(()))
        }

        fn call(&mut self, request: RequestPacket) -> Self::Future {
            self.requests.lock().expect("recording lock should not be poisoned").extend(
                request.requests().iter().map(|request| RecordedRpcRequest {
                    method: request.method().to_owned(),
                    params: request.params().map(|params| params.get().to_owned()),
                }),
            );
            self.inner.call(request)
        }
    }

    fn mock_client_with_recording_l1(
        asserter: Asserter,
    ) -> (Client, StdArc<Mutex<Vec<RecordedRpcRequest>>>) {
        let requests = StdArc::new(Mutex::new(Vec::new()));
        let transport =
            RecordingTransport { inner: MockTransport::new(asserter), requests: requests.clone() };
        let l1_provider = ProviderBuilder::new().connect_client(RpcClient::new(transport, true));
        let mut client = mock_client_with_l1_asserter(Asserter::new());
        client.l1_provider = l1_provider.clone();
        client.shasta.inbox = InboxInstance::new(Address::ZERO, l1_provider);
        (client, requests)
    }

    async fn build_syncer() -> EventSyncer {
        let client_config = ClientConfig {
            l1_provider_source: SubscriptionSource::Http(
                Url::parse("http://localhost:8545").expect("valid http url"),
            ),
            l2_provider_url: Url::parse("http://localhost:8545").expect("valid http url"),
            l2_auth_provider_url: Url::parse("http://localhost:8551").expect("valid http url"),
            jwt_secret: PathBuf::from("/dev/null"),
            inbox_address: Address::ZERO,
        };
        let cfg = DriverConfig::new(
            client_config,
            Duration::from_secs(1),
            Url::parse("http://localhost:5052").expect("valid beacon url"),
            None,
            None,
            true,
        );

        let (preconf_tx, preconf_rx) = mpsc::channel(PRECONF_CHANNEL_CAPACITY);
        let blob_source =
            BlobDataSource::new(None, None, true).await.expect("blob data source should build");
        EventSyncer {
            rpc: mock_client_with_l1_asserter(Asserter::new()),
            cfg,
            checkpoint_resume_head: Arc::new(CheckpointResumeHead::default()),
            blob_source: Arc::new(blob_source),
            preconf_tx: Some(preconf_tx),
            preconf_rx: Mutex::new(Some(preconf_rx)),
            preconf_ingress_ready: Arc::new(AtomicBool::new(false)),
            preconf_ingress_notify: Arc::new(Notify::new()),
        }
    }

    /// L1 block response with explicit height, hash, and parent hash for orphan-proof tests.
    fn l1_block_at(number: u64, hash: B256, parent_hash: B256) -> Option<RpcBlock<TxEnvelope>> {
        let mut block = RpcBlock::<TxEnvelope>::default();
        block.header.number = number;
        block.header.hash = hash;
        block.header.parent_hash = parent_hash;
        Some(block)
    }

    /// Build a syncer over `asserter` and run the orphan check, returning its raw result.
    ///
    /// Callers push the L1 provider responses onto `asserter` first (and keep a clone when the
    /// test also asserts the drained queue), then assert on the returned result themselves.
    async fn check_orphaned_proposal_log(
        asserter: Asserter,
        block_hash: B256,
        log_block_number: Option<u64>,
    ) -> Result<bool, SyncError> {
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        syncer
            .proposal_log_canonicality(block_hash, log_block_number)
            .await
            .map(|canonicality| canonicality == ProposalLogCanonicality::Orphaned)
    }

    fn sample_event_log_with_block_hash(block_hash: B256) -> Log {
        Log {
            inner: alloy::primitives::Log::empty(),
            block_hash: Some(block_hash),
            block_number: Some(1),
            block_timestamp: None,
            transaction_hash: Some(B256::from([9u8; 32])),
            transaction_index: Some(0),
            log_index: Some(0),
            removed: false,
        }
    }

    fn sample_proposed_log(proposal_id: u64, block_hash: B256, transaction_hash: B256) -> Log {
        let proposed = Proposed {
            id: U48::from(proposal_id),
            proposer: Address::from([proposal_id as u8; 20]),
            parentProposalHash: FixedBytes::from([proposal_id as u8; 32]),
            endOfSubmissionWindowTimestamp: U48::from(1u64),
            basefeeSharingPctg: 0,
            sources: vec![sample_derivation_source(vec![FixedBytes::ZERO], false)],
        };

        Log {
            inner: alloy::primitives::Log::new_from_event_unchecked(Address::ZERO, proposed)
                .reserialize(),
            block_hash: Some(block_hash),
            block_number: Some(proposal_id),
            block_timestamp: None,
            transaction_hash: Some(transaction_hash),
            transaction_index: Some(0),
            log_index: Some(0),
            removed: false,
        }
    }

    #[test]
    fn processed_proposal_log_cache_skips_only_exact_reconnect_replay() {
        let original = sample_proposed_log(1, B256::from([0x11; 32]), B256::from([0x21; 32]));
        let replacement = sample_proposed_log(1, B256::from([0x12; 32]), B256::from([0x22; 32]));
        let mut cache = ProcessedProposalLogCache::default();

        cache.record_processed(std::slice::from_ref(&original));

        assert!(cache.retain_unprocessed(vec![original]).is_empty());
        assert_eq!(cache.retain_unprocessed(vec![replacement]).len(), 1);
    }

    #[test]
    fn processed_proposal_log_cache_invalidates_entries_above_reorg_ancestor() {
        let ancestor_log = sample_proposed_log(10, B256::from([0x31; 32]), B256::from([0x41; 32]));
        let reorged_log = sample_proposed_log(11, B256::from([0x32; 32]), B256::from([0x42; 32]));
        let mut cache = ProcessedProposalLogCache::default();
        cache.record_processed(&[ancestor_log.clone(), reorged_log.clone()]);

        cache.invalidate_after(10);

        assert!(cache.retain_unprocessed(vec![ancestor_log]).is_empty());
        assert_eq!(cache.retain_unprocessed(vec![reorged_log]).len(), 1);
    }

    #[test]
    fn processed_proposal_log_cache_evicts_oldest_entry_at_capacity() {
        let mut cache = ProcessedProposalLogCache::default();
        let logs = (1..=PROCESSED_PROPOSAL_LOG_CACHE_CAPACITY as u64 + 1)
            .map(|id| {
                sample_proposed_log(id, B256::from(U256::from(id)), B256::from(U256::from(id + 1)))
            })
            .collect::<Vec<_>>();

        for log in &logs {
            cache.record_processed(std::slice::from_ref(log));
        }

        assert_eq!(cache.retain_unprocessed(vec![logs[0].clone()]).len(), 1);
        assert!(cache.retain_unprocessed(vec![logs.last().unwrap().clone()]).is_empty());
    }

    #[test]
    fn scanner_reconnect_delay_backs_off_exponentially_to_the_configured_cap() {
        let cap = Duration::from_secs(12);
        let delays: Vec<u64> =
            (0..7).map(|failures| scanner_reconnect_delay(cap, failures).as_secs()).collect();
        assert_eq!(delays, vec![1, 2, 4, 8, 12, 12, 12]);
    }

    #[test]
    fn scanner_reconnect_delay_never_exceeds_a_small_configured_interval() {
        let cap = Duration::from_secs(2);
        assert_eq!(scanner_reconnect_delay(cap, 0), Duration::from_secs(1));
        assert_eq!(scanner_reconnect_delay(cap, 5), cap);
        assert_eq!(scanner_reconnect_delay(Duration::ZERO, 3), Duration::ZERO);
    }

    #[test]
    fn scanner_reconnect_delay_saturates_on_large_failure_counts() {
        let cap = Duration::from_secs(12);
        assert_eq!(scanner_reconnect_delay(cap, u32::MAX), cap);
    }

    #[test]
    fn scanner_reconnect_delay_reaches_a_configured_cap_above_sixty_four_seconds() {
        let cap = Duration::from_secs(120);
        assert_eq!(scanner_reconnect_delay(cap, 6), Duration::from_secs(64));
        assert_eq!(scanner_reconnect_delay(cap, 7), cap);
    }

    #[test]
    fn scanner_reconnect_backoff_keeps_escalating_without_successful_live_activity() {
        let cap = Duration::from_secs(12);
        let mut state = ScannerReconnectState::default();

        let delays = (0..5)
            .map(|_| {
                state.begin_generation();
                state.mark_successful_batch();
                state.mark_switching_to_live();
                state.next_delay(cap).as_secs()
            })
            .collect::<Vec<_>>();

        assert_eq!(delays, vec![1, 2, 4, 8, 12]);
    }

    #[test]
    fn scanner_reconnect_backoff_resets_after_successful_live_activity() {
        let cap = Duration::from_secs(12);
        let mut state = ScannerReconnectState::default();

        state.begin_generation();
        assert_eq!(state.next_delay(cap), Duration::from_secs(1));
        state.begin_generation();
        assert_eq!(state.next_delay(cap), Duration::from_secs(2));

        state.begin_generation();
        state.mark_switching_to_live();
        state.mark_successful_batch();

        assert_eq!(state.next_delay(cap), Duration::from_secs(1));
    }

    fn sample_core_state(next_proposal_id: u64) -> CoreState {
        CoreState {
            nextProposalId: U48::from(next_proposal_id),
            lastProposalBlockId: U48::ZERO,
            lastFinalizedProposalId: U48::ZERO,
            lastFinalizedTimestamp: U48::ZERO,
            lastCheckpointTimestamp: U48::ZERO,
            lastFinalizedBlockHash: FixedBytes::ZERO,
        }
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn finalized_snapshot_retries_only_known_historical_state_unavailable_errors() {
        let historical_state_errors = [
            "historical state is not available",
            "required historical state unavailable (reexec=128)",
            concat!(
                "historical state 0x",
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                " is not available"
            ),
            concat!(
                "historical state ",
                "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                " is not available"
            ),
            "state histories haven't been fully indexed yet",
        ];

        for (attempt, error_message) in historical_state_errors.into_iter().enumerate() {
            let unavailable_before =
                DriverMetrics::event_sync_finalized_state_unavailable_total().get();
            let asserter = Asserter::new();
            let first_hash = B256::from([(attempt + 1) as u8; 32]);
            let retried_hash = B256::from([(attempt + 11) as u8; 32]);
            asserter.push_success(&l1_block_at(100, first_hash, B256::ZERO));
            push_geth_server_error(&asserter, error_message);
            asserter.push_success(&l1_block_at(101, retried_hash, first_hash));
            let core_state = sample_core_state(8);
            asserter.push_success(&Bytes::from(getCoreStateCall::abi_encode_returns(&core_state)));

            let (rpc, recorded_requests) = mock_client_with_recording_l1(asserter.clone());
            let syncer = EventSyncer { rpc, ..build_syncer().await };
            let snapshot_read = syncer.finalized_l1_snapshot();
            tokio::pin!(snapshot_read);

            assert!(
                timeout(Duration::from_millis(100), &mut snapshot_read).await.is_err(),
                "known historical-state gap must remain pending for retry: {error_message}",
            );
            tokio::time::advance(syncer.cfg.retry_interval).await;
            let snapshot = timeout(Duration::from_millis(100), &mut snapshot_read)
                .await
                .expect("retry should complete after the configured interval")
                .expect("retry should succeed")
                .expect("finalized block should be available after retry");

            assert_eq!(snapshot.block_number, 101);
            assert_eq!(snapshot.block_hash, retried_hash);
            assert_eq!(snapshot.finalized_safe_proposal_id, 7);
            assert!(
                DriverMetrics::event_sync_finalized_state_unavailable_total().get() >
                    unavailable_before,
                "event sync must expose the degraded finalized-state read"
            );
            assert!(asserter.read_q().is_empty(), "retry must re-read the finalized block");

            let recorded_requests =
                recorded_requests.lock().expect("recording lock should not be poisoned");
            let finalized_header_params = recorded_requests
                .iter()
                .filter(|request| request.method == "eth_getBlockByNumber")
                .map(|request| {
                    request.params.as_deref().expect("eth_getBlockByNumber should carry params")
                })
                .collect::<Vec<_>>();
            assert_eq!(
                finalized_header_params.len(),
                2,
                "retry must fetch a fresh finalized header"
            );
            assert!(
                finalized_header_params.iter().all(|params| params.contains("\"finalized\"")),
                "every retry header lookup must use the finalized tag"
            );
            assert!(
                finalized_header_params.iter().all(|params| !params.contains("\"latest\"")),
                "historical-state retry must never fetch a latest header"
            );

            let eth_call_params = recorded_requests
                .iter()
                .filter(|request| request.method == "eth_call")
                .map(|request| request.params.as_deref().expect("eth_call should carry params"))
                .collect::<Vec<_>>();
            assert_eq!(eth_call_params.len(), 2, "each finalized header needs one state read");
            assert!(eth_call_params[0].contains(&first_hash.to_string()));
            assert!(eth_call_params[1].contains(&retried_hash.to_string()));
            assert!(
                eth_call_params.iter().all(|params| !params.contains("\"latest\"")),
                "historical-state retry must never issue a latest-state eth_call"
            );
        }
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn finalized_snapshot_probe_surfaces_historical_state_gap_without_retrying() {
        let asserter = Asserter::new();
        asserter.push_success(&l1_block_at(100, B256::from([1u8; 32]), B256::ZERO));
        push_geth_server_error(&asserter, "historical state is not available");
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };

        let result = timeout(Duration::from_millis(100), syncer.try_finalized_l1_snapshot())
            .await
            .expect("a single finalized snapshot probe must not wait for a retry")
            .expect_err("the historical-state gap must be surfaced to the caller");

        assert!(matches!(result, SyncError::HistoricalStateUnavailable { .. }));
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn finalized_snapshot_does_not_retry_unrelated_historical_state_errors() {
        let asserter = Asserter::new();
        asserter.push_success(&l1_block_at(100, B256::from([1u8; 32]), B256::ZERO));
        push_geth_server_error(&asserter, "historical state database is not available");
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };

        let result = timeout(Duration::from_millis(100), syncer.try_finalized_l1_snapshot())
            .await
            .expect("unrelated RPC error must fail without entering the retry loop");

        assert!(matches!(result, Err(SyncError::Rpc(RpcClientError::Provider(_)))));
    }

    #[tokio::test]
    async fn finalized_snapshot_treats_null_block_as_pre_finality() {
        let asserter = Asserter::new();
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };

        let snapshot = syncer
            .try_finalized_l1_snapshot()
            .await
            .expect("reth returns null when no finalized block exists yet");

        assert!(snapshot.is_none());
    }

    #[tokio::test]
    async fn finalized_snapshot_returns_none_only_for_explicit_pre_finality_error() {
        let asserter = Asserter::new();
        push_geth_server_error(&asserter, crate::sync::FINALIZED_BLOCK_NOT_FOUND);
        let syncer = EventSyncer {
            rpc: mock_client_with_l1_asserter(asserter.clone()),
            ..build_syncer().await
        };

        let snapshot = syncer
            .try_finalized_l1_snapshot()
            .await
            .expect("explicit geth no-finality response should remain compatible");

        assert!(snapshot.is_none());
        assert!(asserter.read_q().is_empty());
    }

    #[tokio::test]
    async fn proposal_log_is_orphaned_when_missing_by_hash_and_canonical_hash_differs() {
        let asserter = Asserter::new();
        // The reorged-out block is no longer served by hash and the finalized block sits at the
        // log height with a different hash, proving the source block left the canonical chain.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(1, B256::from([6u8; 32]), B256::ZERO));

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([1u8; 32]), Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_missing_by_hash_but_still_canonical() {
        let asserter = Asserter::new();
        let block_hash = B256::from([8u8; 32]);
        // A lagging or mixed RPC backend cannot resolve the hash, but the finalized block at
        // the log height carries the same hash: the block is canonical and the by-hash miss
        // was transient, so the log must stay retryable instead of being skipped.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(1, block_hash, B256::ZERO));

        let is_orphaned = check_orphaned_proposal_log(asserter, block_hash, Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_finalized_ancestor_is_missing() {
        let asserter = Asserter::new();
        // The finalized block anchors the walk, but the hop toward the log height cannot be
        // resolved, so no mismatch is proven and the log stays retryable.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(3, B256::from([0xf3u8; 32]), B256::from([0xf2u8; 32])));
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([5u8; 32]), Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_missing_by_hash_without_height() {
        let asserter = Asserter::new();
        // The hash is gone and the log carries no block number, so there is no canonical row
        // to compare against — without a proven mismatch the log must stay retryable.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([9u8; 32]), None)
            .await
            .expect("block lookup should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_l1_block_is_still_canonical() {
        let asserter = Asserter::new();
        let block_hash = B256::from([2u8; 32]);
        // The block resolves by hash and the finalized block at its height carries the same
        // hash, so the derivation failure came from downstream processing.
        asserter.push_success(&l1_block_at(1, block_hash, B256::ZERO));
        asserter.push_success(&l1_block_at(1, block_hash, B256::ZERO));

        let is_orphaned = check_orphaned_proposal_log(asserter, block_hash, Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_orphaned_when_stored_block_is_not_canonical() {
        let asserter = Asserter::new();
        // Nodes keep serving reorged-out blocks by hash, so the by-hash lookup succeeds...
        asserter.push_success(&l1_block_at(1, B256::from([4u8; 32]), B256::ZERO));
        // ...but the finalized child's parent hash differs at the log height.
        asserter.push_success(&l1_block_at(2, B256::from([0xf2u8; 32]), B256::from([6u8; 32])));

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([4u8; 32]), Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_orphaned_after_walking_finalized_ancestry() {
        let asserter = Asserter::new();
        // The finalized block sits two above the log height; one content-addressed hop reaches
        // the log-height child, whose parent hash differs from the log's block hash.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(3, B256::from([0xf3u8; 32]), B256::from([0xf2u8; 32])));
        asserter.push_success(&l1_block_at(2, B256::from([0xf2u8; 32]), B256::from([6u8; 32])));

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([7u8; 32]), Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_walked_ancestor_matches() {
        let asserter = Asserter::new();
        let block_hash = B256::from([7u8; 32]);
        // Same walk, but the ancestor at the log height is the log's own block: canonical.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(3, B256::from([0xf3u8; 32]), B256::from([0xf2u8; 32])));
        asserter.push_success(&l1_block_at(2, B256::from([0xf2u8; 32]), block_hash));

        let is_orphaned = check_orphaned_proposal_log(asserter, block_hash, Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_ancestor_height_is_inconsistent() {
        let asserter = Asserter::new();
        // A hop returning a block at the wrong height cannot extend the proof; treat it as
        // unproven instead of walking further.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(3, B256::from([0xf3u8; 32]), B256::from([0xf2u8; 32])));
        asserter.push_success(&l1_block_at(7, B256::from([0xf2u8; 32]), B256::ZERO));

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([7u8; 32]), Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_ancestry_walk_exceeds_cap() {
        let asserter = Asserter::new();
        // Finality this far above the log height is unreachable for live orphan candidates;
        // the capped walk stays retryable instead of issuing an unbounded chain of hops.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(1000, B256::from([0xf1u8; 32]), B256::ZERO));

        let is_orphaned =
            check_orphaned_proposal_log(asserter.clone(), B256::from([8u8; 32]), Some(1))
                .await
                .expect("block lookups should succeed");

        assert!(!is_orphaned);
        assert!(asserter.read_q().is_empty(), "capped walk must not fetch ancestors");
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_without_ancestor_fetch_at_one_over_cap_distance() {
        let asserter = Asserter::new();
        // Log height 1 vs finalized height cap + 2 puts the walk distance at exactly cap + 1,
        // the smallest beyond-cap distance: the guard must trip before any ancestor hop.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(
            MAX_ORPHAN_PROOF_ANCESTRY_WALK + 2,
            B256::from([0xf1u8; 32]),
            B256::from([0xf0u8; 32]),
        ));

        let is_orphaned =
            check_orphaned_proposal_log(asserter.clone(), B256::from([8u8; 32]), Some(1))
                .await
                .expect("block lookups should succeed");

        assert!(!is_orphaned);
        assert!(asserter.read_q().is_empty(), "one-over-cap distance must not fetch ancestors");
    }

    #[tokio::test]
    async fn proposal_log_ancestry_walk_starts_at_exact_cap_distance() {
        let asserter = Asserter::new();
        // Log height 1 vs finalized height cap + 1 puts the walk distance at exactly the cap,
        // the largest in-cap distance: the walk must start, and its first (missing) ancestor
        // hop leaves the log retryable.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(
            MAX_ORPHAN_PROOF_ANCESTRY_WALK + 1,
            B256::from([0xf1u8; 32]),
            B256::from([0xf0u8; 32]),
        ));
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);

        let is_orphaned =
            check_orphaned_proposal_log(asserter.clone(), B256::from([8u8; 32]), Some(1))
                .await
                .expect("block lookups should succeed");

        assert!(!is_orphaned);
        assert!(
            asserter.read_q().is_empty(),
            "exact-cap distance must fetch the first ancestor hop"
        );
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_mismatch_height_is_not_finalized() {
        let asserter = Asserter::new();
        // The hash misses and the finalized height (0) has not reached the log height (1): the
        // provider may be lagging the scanner or briefly following a losing fork, so nothing
        // can be proven and the log must stay retryable without any ancestry fetch.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(0, B256::ZERO, B256::ZERO));

        let is_orphaned =
            check_orphaned_proposal_log(asserter.clone(), B256::from([10u8; 32]), Some(1))
                .await
                .expect("block lookups should succeed");

        assert!(!is_orphaned);
        assert!(asserter.read_q().is_empty(), "unfinalized height must not fetch ancestors");
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_when_finalized_height_is_unavailable() {
        let asserter = Asserter::new();
        // Without a finalized block there is no immutable chain to anchor the proof, so no
        // mismatch can be proven and the log stays retryable.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([11u8; 32]), Some(1))
            .await
            .expect("block lookups should succeed");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_is_retryable_before_first_l1_finality() {
        let asserter = Asserter::new();
        // Fresh chains report "finalized block not found" until the first finalized epoch;
        // treat it as "finality unavailable" rather than an error, keeping the log retryable.
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        push_geth_server_error(&asserter, crate::sync::FINALIZED_BLOCK_NOT_FOUND);

        let is_orphaned = check_orphaned_proposal_log(asserter, B256::from([12u8; 32]), Some(1))
            .await
            .expect("pre-finality lookup should not error");

        assert!(!is_orphaned);
    }

    #[tokio::test]
    async fn proposal_log_reorg_check_is_transient_on_finalized_rpc_error() {
        let asserter = Asserter::new();
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_failure_msg("boom");

        let err = check_orphaned_proposal_log(asserter, B256::from([13u8; 32]), Some(1))
            .await
            .expect_err("finalized lookup failure should be surfaced");

        assert!(matches!(err, SyncError::Rpc(RpcClientError::Provider(_))));
    }

    #[tokio::test]
    async fn proposal_log_reorg_check_is_transient_on_rpc_error() {
        let asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_l1_asserter(asserter.clone()),
            ..build_syncer().await
        };
        asserter.push_failure_msg("boom");

        let log = sample_event_log_with_block_hash(B256::from([3u8; 32]));
        let err = syncer
            .proposal_log_canonicality(
                log.block_hash.expect("test log should include block hash"),
                log.block_number,
            )
            .await
            .expect_err("rpc lookup failure should be surfaced");

        assert!(matches!(err, SyncError::Rpc(RpcClientError::Provider(_))));
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn process_log_batch_skips_orphaned_proposal_log_and_continues_batch() {
        let orphaned_block_hash = B256::from([0x11; 32]);
        let orphaned_tx_hash = B256::from([0x21; 32]);
        let later_tx_hash = B256::from([0x22; 32]);
        let asserter = Asserter::new();
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(1, B256::from([0x66; 32]), B256::ZERO));

        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let path = MockProductionPath::failing_for([orphaned_tx_hash]);
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(Arc::new(path.clone()), None)));

        let result = timeout(
            Duration::from_millis(250),
            syncer.process_log_batch(
                router,
                vec![
                    sample_proposed_log(1, orphaned_block_hash, orphaned_tx_hash),
                    sample_proposed_log(2, B256::from([0x12; 32]), later_tx_hash),
                ],
            ),
        )
        .await;

        assert!(
            matches!(result, Ok(Ok(Some(completed)))
                if completed.proposal_id == 2 && completed.l1_number == 2 &&
                    completed.l1_hash == B256::from([0x12; 32]) && completed.height == 2 &&
                    completed.hash == sample_engine_outcome(2).block_hash()),
            "orphaned log should be skipped so a later log in the same batch still processes",
        );
        assert_eq!(path.seen_tx_hashes(), vec![orphaned_tx_hash, later_tx_hash]);
    }

    #[tokio::test]
    async fn process_log_batch_fails_when_proposal_log_missing_block_hash() {
        let syncer = EventSyncer {
            rpc: mock_client_with_l1_asserter(Asserter::new()),
            ..build_syncer().await
        };
        let path = MockProductionPath::default();
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(Arc::new(path.clone()), None)));
        let mut log = sample_proposed_log(1, B256::from([0x31; 32]), B256::from([0x41; 32]));
        log.block_hash = None;

        let err = syncer
            .process_log_batch(router, vec![log])
            .await
            .expect_err("missing block hash should fail the batch");

        assert!(matches!(
            err,
            SyncError::MissingProposalLogBlockHash { tx_hash: Some(_), block_number: Some(1) }
        ));
        assert!(path.seen_tx_hashes().is_empty());
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn process_log_batch_retries_when_orphan_recheck_errors() {
        let retry_block_hash = B256::from([0x51; 32]);
        let retry_tx_hash = B256::from([0x61; 32]);
        let asserter = Asserter::new();
        asserter.push_failure_msg("boom");

        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let path = MockProductionPath::failing_once_for([retry_tx_hash]);
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(Arc::new(path.clone()), None)));

        let result = timeout(
            Duration::from_millis(250),
            syncer.process_log_batch(
                router,
                vec![sample_proposed_log(1, retry_block_hash, retry_tx_hash)],
            ),
        )
        .await;

        assert!(
            matches!(result, Ok(Ok(Some(completed)))
                if completed.proposal_id == 1 && completed.l1_number == 1 &&
                    completed.l1_hash == retry_block_hash && completed.height == 1 &&
                    completed.hash == sample_engine_outcome(1).block_hash()),
            "recheck rpc errors should keep the log retryable until a later attempt succeeds",
        );
        assert_eq!(path.seen_tx_hashes(), vec![retry_tx_hash, retry_tx_hash]);
    }

    #[test]
    fn fatal_proposal_processing_errors_are_newpayload_invalid_only() {
        assert!(is_fatal_proposal_processing_error(&DriverError::Sync(SyncError::Derivation(
            DerivationError::Engine(EngineSubmissionError::InvalidBlock(1, "invalid".into()))
        ))));
        // ACCEPTED is transient on taiko-geth (returned while parent state is unavailable) and
        // forkchoice INVALID can reflect an unknown head; both must stay retryable.
        assert!(!is_fatal_proposal_processing_error(&DriverError::Sync(SyncError::Derivation(
            DerivationError::Engine(EngineSubmissionError::UnexpectedPayloadStatus(
                1,
                "ACCEPTED".into()
            ))
        ))));
        assert!(!is_fatal_proposal_processing_error(&DriverError::Sync(SyncError::Derivation(
            DerivationError::Engine(EngineSubmissionError::UnexpectedPayloadStatus(
                1,
                "forkchoice INVALID: bad head".into()
            ))
        ))));
        assert!(!is_fatal_proposal_processing_error(&DriverError::Sync(SyncError::Derivation(
            DerivationError::Engine(EngineSubmissionError::EngineSyncing(1))
        ))));
        assert!(!is_fatal_proposal_processing_error(&DriverError::Sync(SyncError::Rpc(
            RpcClientError::Provider("boom".into())
        ))));
        assert!(!is_fatal_proposal_processing_error(&DriverError::Other(anyhow!("boom"))));
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn process_log_batch_aborts_without_retry_on_fatal_engine_verdict() {
        let fatal_block_hash = B256::from([0x71; 32]);
        let fatal_tx_hash = B256::from([0x81; 32]);
        let asserter = Asserter::new();
        // Finalized ancestry resolves the source block as canonical, so the deterministic engine
        // verdict must abort instead of retrying forever.
        asserter.push_success(&l1_block_at(1, fatal_block_hash, B256::ZERO));
        asserter.push_success(&l1_block_at(1, fatal_block_hash, B256::ZERO));

        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let path = MockProductionPath::fatal();
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(Arc::new(path.clone()), None)));

        let result = timeout(
            Duration::from_millis(250),
            syncer.process_log_batch(
                router,
                vec![sample_proposed_log(1, fatal_block_hash, fatal_tx_hash)],
            ),
        )
        .await;

        let err = result
            .expect("fatal verdict should abort immediately instead of exhausting the timeout")
            .expect_err("fatal engine verdict on a proven-canonical log should surface an error");
        assert!(matches!(
            err,
            SyncError::Derivation(DerivationError::Engine(EngineSubmissionError::InvalidBlock(..)))
        ));
        assert_eq!(
            path.seen_tx_hashes(),
            vec![fatal_tx_hash],
            "a deterministic engine verdict on a proven-canonical log must not be retried"
        );
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn process_log_batch_keeps_retrying_fatal_verdict_without_canonical_proof() {
        let stale_block_hash = B256::from([0x72; 32]);
        let stale_tx_hash = B256::from([0x82; 32]);
        let asserter = Asserter::new();
        // Two attempts' worth of responses. The by-hash recheck resolves the block with the
        // log's own hash — the matching view a lagging backend would report — but L1 finality
        // has not reached the log height, and a mutable view below finality cannot prove
        // canonicality strongly enough to terminate event sync: the fatal verdict must keep
        // retrying instead of aborting on a possibly-reorged log.
        for _ in 0..2 {
            asserter.push_success(&l1_block_at(1, stale_block_hash, B256::ZERO));
            asserter.push_success(&l1_block_at(0, B256::ZERO, B256::ZERO));
        }

        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let path = MockProductionPath::fatal();
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(Arc::new(path.clone()), None)));

        let result = timeout(
            Duration::from_millis(250),
            syncer.process_log_batch(
                router,
                vec![sample_proposed_log(1, stale_block_hash, stale_tx_hash)],
            ),
        )
        .await;

        assert!(
            result.is_err(),
            "an unproven fatal verdict must keep retrying rather than abort the batch"
        );
        assert!(
            path.seen_tx_hashes().len() >= 2,
            "the proposal should be retried while canonicality stays unproven"
        );
    }

    #[tokio::test]
    async fn preconf_submit_rejected_before_first_event_sync_gate() {
        let syncer = build_syncer().await;
        let payload = PreconfPayload::new(sample_payload(1), B256::ZERO);
        let err = syncer
            .submit_preconfirmation_payload_with_timeout(payload, Duration::from_millis(10))
            .await
            .expect_err("expected ingress not ready error");

        assert!(matches!(err, DriverError::PreconfIngressNotReady));
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn default_preconfirmation_submission_waits_24_seconds_for_response() {
        let l2_asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_asserters(
                Asserter::new(),
                l2_asserter.clone(),
                Asserter::new(),
                Address::ZERO,
            ),
            ..build_syncer().await
        };
        syncer.preconf_ingress_ready.store(true, Ordering::Release);
        // Materialization lookup misses, then the empty confirmed head keeps block 1 non-stale.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);

        let submission = syncer
            .submit_preconfirmation_payload(PreconfPayload::new(sample_payload(1), B256::ZERO));
        tokio::pin!(submission);

        assert!(
            timeout(Duration::from_secs(23), submission.as_mut()).await.is_err(),
            "the default response wait must remain active through 23 seconds"
        );
        let err = timeout(Duration::from_secs(2), submission.as_mut())
            .await
            .expect("the default response wait should finish at 24 seconds")
            .expect_err("an unconsumed queued job should time out");

        assert!(matches!(
            err,
            DriverError::PreconfResponseTimeout { waited }
                if waited == Duration::from_secs(24)
        ));
    }

    /// Spawn the ingress loop with mock production paths, returning its job sender.
    ///
    /// The gate is left untouched: tests own the `ready_flag` transitions the way the event
    /// loop does in production.
    async fn spawn_test_preconf_ingress(
        l2_asserter: Asserter,
        path: MockProductionPath,
        ready_flag: Arc<AtomicBool>,
    ) -> PreconfSender {
        let rpc = mock_client_with_asserters(
            Asserter::new(),
            l2_asserter,
            Asserter::new(),
            Address::ZERO,
        );
        let syncer = EventSyncer { rpc: rpc.clone(), ..build_syncer().await };
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(
            Arc::new(MockProductionPath::default()),
            Some(Arc::new(path) as Arc<dyn BlockProductionPath + Send + Sync>),
        )));
        let (tx, rx) = mpsc::channel(4);

        syncer.spawn_preconf_ingress(router, rx, rpc, ready_flag);

        tx
    }

    /// Enqueue one preconfirmation job for `block_number` and await its processing result.
    async fn enqueue_preconf_job(
        tx: &PreconfSender,
        block_number: u64,
    ) -> Result<PreconfSubmissionOutcome, DriverError> {
        let (respond_to, response) = oneshot::channel();
        tx.send(PreconfJob {
            payload: StdArc::new(PreconfPayload::new(sample_payload(block_number), B256::ZERO)),
            respond_to,
        })
        .await
        .expect("ingress queue should accept the job");

        timeout(Duration::from_secs(1), response)
            .await
            .expect("ingress loop should answer the queued job")
            .expect("ingress loop should not drop the response channel")
    }

    #[tokio::test]
    async fn preconf_ingress_loop_rejects_queued_jobs_while_ingress_closed() {
        let l2_asserter = Asserter::new();
        // Materialization probe: no per-block origin row yet.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);
        // Confirmed-boundary read for the no-gate path; must stay unconsumed once the closed
        // gate rejects the job before reading the boundary.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);

        let path = MockProductionPath::default();
        let ready_flag = Arc::new(AtomicBool::new(false));
        let tx = spawn_test_preconf_ingress(l2_asserter, path.clone(), ready_flag.clone()).await;

        // The event loop owns the gate and has not opened it (or a reconnect close landed
        // right after this loop spawned), so the queued job must bounce even though the
        // consumer task is already running.
        let result = enqueue_preconf_job(&tx, 1).await;

        assert!(matches!(result, Err(DriverError::PreconfIngressNotReady)));
        assert!(path.produced_blocks().is_empty());
    }

    #[tokio::test]
    async fn preconf_ingress_loop_processes_jobs_while_ingress_open() {
        let l2_asserter = Asserter::new();
        // Materialization probe: no per-block origin row yet.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);
        // Confirmed boundary unwritten: genesis boundary 0, so block 1 is not stale.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);

        let path = MockProductionPath::default();
        let ready_flag = Arc::new(AtomicBool::new(false));
        let tx = spawn_test_preconf_ingress(l2_asserter, path.clone(), ready_flag.clone()).await;

        // Simulate the event loop opening the gate after a passed confirmed-sync probe.
        ready_flag.store(true, Ordering::Release);
        let result = enqueue_preconf_job(&tx, 1).await;

        assert!(result.is_ok());
        assert_eq!(path.produced_blocks(), vec![1]);
    }

    #[tokio::test]
    async fn materialized_preconfirmation_requires_expected_parent() {
        let l2_asserter = Asserter::new();
        let client = mock_client_with_asserters(
            Asserter::new(),
            l2_asserter.clone(),
            Asserter::new(),
            Address::ZERO,
        );
        let mut attributes = sample_payload(2);
        attributes.l1_origin.build_payload_args_id = [0x11; 8];
        let origin = attributes.l1_origin.clone();
        let expected_parent_hash = B256::from([0x22; 32]);
        let payload = PreconfPayload::new(attributes.clone(), expected_parent_hash);

        let mut block = RpcBlock::<TxEnvelope>::default();
        block.header.parent_hash = B256::from([0x33; 32]);
        block.header.number = 2;
        block.header.beneficiary = attributes.payload_attributes.suggested_fee_recipient;
        block.header.mix_hash = attributes.payload_attributes.prev_randao;
        block.header.gas_limit = attributes.block_metadata.gas_limit;
        block.header.timestamp = attributes.payload_attributes.timestamp;
        block.header.extra_data = attributes.block_metadata.extra_data.clone();
        block.header.base_fee_per_gas = Some(0);

        l2_asserter.push_success(&Some(origin));
        l2_asserter.push_success(&Some(block));

        assert!(
            materialized_preconfirmation_block_hash(&client, &payload)
                .await
                .expect("materialization lookup should succeed")
                .is_none()
        );
    }

    #[tokio::test]
    async fn materialized_preconfirmation_returns_observed_block_hash() {
        let l2_asserter = Asserter::new();
        let client = mock_client_with_asserters(
            Asserter::new(),
            l2_asserter.clone(),
            Asserter::new(),
            Address::ZERO,
        );
        let mut attributes = sample_payload(2);
        attributes.l1_origin.build_payload_args_id = [0x11; 8];
        let origin = attributes.l1_origin.clone();
        let expected_parent_hash = B256::from([0x22; 32]);
        let payload = PreconfPayload::new(attributes.clone(), expected_parent_hash);

        let observed_block_hash = B256::from([0x66; 32]);
        let mut block = RpcBlock::<TxEnvelope>::default();
        block.header.hash = observed_block_hash;
        block.header.parent_hash = expected_parent_hash;
        block.header.number = 2;
        block.header.beneficiary = attributes.payload_attributes.suggested_fee_recipient;
        block.header.mix_hash = attributes.payload_attributes.prev_randao;
        block.header.gas_limit = attributes.block_metadata.gas_limit;
        block.header.timestamp = attributes.payload_attributes.timestamp;
        block.header.extra_data = attributes.block_metadata.extra_data.clone();
        block.header.base_fee_per_gas = Some(0);

        l2_asserter.push_success(&Some(origin));
        l2_asserter.push_success(&Some(block));

        assert_eq!(
            materialized_preconfirmation_block_hash(&client, &payload)
                .await
                .expect("materialization lookup should succeed"),
            Some(observed_block_hash)
        );
    }

    #[tokio::test]
    async fn stale_materialized_preconfirmation_reports_stale() {
        let l2_asserter = Asserter::new();
        let client = mock_client_with_asserters(
            Asserter::new(),
            l2_asserter.clone(),
            Asserter::new(),
            Address::ZERO,
        );
        let syncer = EventSyncer { rpc: client, ..build_syncer().await };
        syncer.preconf_ingress_ready.store(true, Ordering::Release);

        let mut attributes = sample_payload(2);
        attributes.l1_origin.build_payload_args_id = [0x44; 8];
        let origin = attributes.l1_origin.clone();
        let expected_parent_hash = B256::from([0x55; 32]);
        let payload = PreconfPayload::new(attributes.clone(), expected_parent_hash);

        let mut block = RpcBlock::<TxEnvelope>::default();
        block.header.parent_hash = expected_parent_hash;
        block.header.number = 2;
        block.header.beneficiary = attributes.payload_attributes.suggested_fee_recipient;
        block.header.mix_hash = attributes.payload_attributes.prev_randao;
        block.header.gas_limit = attributes.block_metadata.gas_limit;
        block.header.timestamp = attributes.payload_attributes.timestamp;
        block.header.extra_data = attributes.block_metadata.extra_data.clone();
        block.header.base_fee_per_gas = Some(0);

        let mut confirmed_head = origin.clone();
        confirmed_head.block_id = U256::from(2u64);
        l2_asserter.push_success(&Some(origin));
        l2_asserter.push_success(&Some(block));
        l2_asserter.push_success(&Some(confirmed_head));

        let outcome = syncer
            .submit_preconfirmation_payload(payload)
            .await
            .expect("materialized payload should return a terminal outcome");

        assert_eq!(outcome, PreconfSubmissionOutcome::Stale);
    }

    #[test]
    fn stale_preconfirmation_boundary_is_inclusive() {
        assert!(is_stale_preconf(42, 42));
        assert!(!is_stale_preconf(43, 42));
    }

    #[tokio::test]
    async fn queued_preconfirmation_reports_stale_after_confirmed_tip_advances() {
        let l2_asserter = Asserter::new();
        let client = mock_client_with_asserters(
            Asserter::new(),
            l2_asserter.clone(),
            Asserter::new(),
            Address::ZERO,
        );
        let syncer = EventSyncer { rpc: client.clone(), ..build_syncer().await };
        let rx = syncer
            .preconf_rx
            .lock()
            .expect("preconfirmation receiver mutex should not be poisoned")
            .take()
            .expect("preconfirmation receiver should be available");
        let path = MockProductionPath::default();
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(
            Arc::new(path.clone()),
            Some(Arc::new(path)),
        )));
        syncer.spawn_preconf_ingress(router, rx, client, Arc::clone(&syncer.preconf_ingress_ready));
        // The event loop owns the gate in production; open it directly here since this test
        // drives the ingress loop without running the event loop.
        syncer.preconf_ingress_ready.store(true, Ordering::Release);

        let mut initial_head = sample_payload(0).l1_origin;
        initial_head.block_id = U256::ZERO;
        let mut advanced_head = initial_head.clone();
        advanced_head.block_id = U256::from(1u64);
        // Pre-enqueue: materialization origin miss, then non-stale head; ingress loop reads the
        // advanced head first (under the router lock) and short-circuits as stale before any
        // materialization lookup.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);
        l2_asserter.push_success(&Some(initial_head));
        l2_asserter.push_success(&Some(advanced_head));

        let outcome = syncer
            .submit_preconfirmation_payload(PreconfPayload::new(sample_payload(1), B256::ZERO))
            .await
            .expect("stale payload should return a terminal outcome");

        assert_eq!(outcome, PreconfSubmissionOutcome::Stale);
    }

    #[tokio::test]
    async fn queued_preconfirmation_binds_inserted_outcome_to_produced_block() {
        let l2_asserter = Asserter::new();
        let client = mock_client_with_asserters(
            Asserter::new(),
            l2_asserter.clone(),
            Asserter::new(),
            Address::ZERO,
        );
        let syncer = EventSyncer { rpc: client.clone(), ..build_syncer().await };
        let rx = syncer
            .preconf_rx
            .lock()
            .expect("preconfirmation receiver mutex should not be poisoned")
            .take()
            .expect("preconfirmation receiver should be available");
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(
            Arc::new(MockProductionPath::default()),
            Some(Arc::new(MockProductionPath::default())),
        )));
        syncer.spawn_preconf_ingress(router, rx, client, Arc::clone(&syncer.preconf_ingress_ready));
        // The event loop owns the gate in production; open it directly here since this test
        // drives the ingress loop without running the event loop.
        syncer.preconf_ingress_ready.store(true, Ordering::Release);

        let mut head = sample_payload(0).l1_origin;
        head.block_id = U256::ZERO;
        // Pre-enqueue: materialization origin miss + non-stale head; ingress loop: non-stale
        // head (under the router lock) + materialization origin miss, then injection.
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);
        l2_asserter.push_success(&Some(head.clone()));
        l2_asserter.push_success(&Some(head));
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);

        let outcome = syncer
            .submit_preconfirmation_payload(PreconfPayload::new(sample_payload(1), B256::ZERO))
            .await
            .expect("inserted payload should return a terminal outcome");

        // The preconfirmation `MockProductionPath` replies with `sample_engine_outcome(1)`,
        // whose block hash is below.
        assert_eq!(
            outcome,
            PreconfSubmissionOutcome::Inserted { block_hash: B256::from([1u8; 32]) }
        );
    }

    #[test]
    fn confirmed_sync_probe_rearms_when_ingress_gate_closes_after_spawn() {
        assert!(should_probe_confirmed_sync(true, true, false, true));
        assert!(!should_probe_confirmed_sync(true, true, true, true));
        assert!(should_probe_confirmed_sync(true, false, false, true));
        assert!(!should_probe_confirmed_sync(true, false, false, false));
        assert!(!should_probe_confirmed_sync(false, true, false, true));
    }

    #[test]
    fn confirmed_sync_probe_success_reflects_snapshot_readiness() {
        let ready = resolve_confirmed_sync_probe(Ok(ConfirmedSyncSnapshot::new(0, None, None)));
        assert!(ready, "successful probe should defer to snapshot readiness");
    }

    #[test]
    fn confirmed_sync_probe_error_keeps_ingress_closed() {
        let ready = resolve_confirmed_sync_probe(Err(SyncError::MissingCheckpointResumeHead));
        assert!(!ready, "probe errors must keep ingress closed until a later successful probe",);
    }

    #[tokio::test]
    async fn try_open_preconf_ingress_keeps_gate_closed_on_probe_error() {
        let l1_asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_l1_asserter(l1_asserter.clone()),
            ..build_syncer().await
        };
        // The core-state read fails, so the probe errors and the gate must stay closed with the
        // consumer unspawned; the timer-driven retry re-runs this probe on the next tick.
        l1_asserter.push_failure_msg("boom");
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(
            Arc::new(MockProductionPath::default()),
            None,
        )));
        let mut preconf_ingress_spawned = false;

        syncer.try_open_preconf_ingress(&router, &mut preconf_ingress_spawned).await;

        assert!(!preconf_ingress_spawned);
        assert!(!syncer.preconf_ingress_ready.load(Ordering::Acquire));
    }

    #[tokio::test]
    async fn try_open_preconf_ingress_opens_gate_and_spawns_consumer_when_probe_passes() {
        let l1_asserter = Asserter::new();
        let l2_asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_asserters(
                l1_asserter.clone(),
                l2_asserter.clone(),
                Asserter::new(),
                Address::ZERO,
            ),
            ..build_syncer().await
        };
        // nextProposalId == 1 makes the confirmed-sync target 0, which is ready even with no
        // head_l1_origin row yet, so a single passed probe must spawn the consumer and open the
        // gate.
        let core_state = sample_core_state(1);
        l1_asserter.push_success(&Bytes::from(getCoreStateCall::abi_encode_returns(&core_state)));
        l2_asserter.push_success(&Option::<RpcL1Origin>::None);
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(
            Arc::new(MockProductionPath::default()),
            None,
        )));
        let mut preconf_ingress_spawned = false;

        syncer.try_open_preconf_ingress(&router, &mut preconf_ingress_spawned).await;

        assert!(preconf_ingress_spawned);
        assert!(syncer.preconf_ingress_ready.load(Ordering::Acquire));
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn close_preconf_ingress_stores_closed_before_router_barrier() {
        let syncer = build_syncer().await;
        let router = Arc::new(AsyncMutex::new(ProductionRouter::new(
            Arc::new(MockProductionPath::default()),
            None,
        )));
        syncer.preconf_ingress_ready.store(true, Ordering::Release);

        // Simulate an in-flight injection holding the router lock: the fair mutex would serve
        // queued waiters ahead of the close, so the gate must already read closed while the
        // close is still blocked on its barrier.
        let in_flight = router.lock().await;
        let blocked_close =
            timeout(Duration::from_millis(50), syncer.close_preconf_ingress(&router)).await;
        assert!(blocked_close.is_err(), "barrier must wait for the in-flight lock holder");
        assert!(
            !syncer.preconf_ingress_ready.load(Ordering::Acquire),
            "gate must be closed before the barrier is acquired"
        );

        drop(in_flight);
        syncer.close_preconf_ingress(&router).await;
    }

    #[tokio::test]
    async fn reset_head_l1_origin_after_reorg_lowers_head_to_latest_canonical_batch_tip() {
        let l1_asserter = Asserter::new();
        let l2_auth_asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_asserters(
                l1_asserter.clone(),
                Asserter::new(),
                l2_auth_asserter.clone(),
                Address::ZERO,
            ),
            ..build_syncer().await
        };

        let core_state = sample_core_state(100);
        let encoded_core_state = Bytes::from(getCoreStateCall::abi_encode_returns(&core_state));
        l1_asserter.push_success(&encoded_core_state);
        l2_auth_asserter.push_success(&Some(U256::from(7_777u64))); // last_certain_block_id_by_batch_id
        l2_auth_asserter.push_success(&Some(U256::from(7_777u64))); // set_head_l1_origin

        syncer.reset_head_l1_origin_after_reorg(1_234).await;

        assert!(l1_asserter.read_q().is_empty());
        assert!(l2_auth_asserter.read_q().is_empty());
    }

    #[tokio::test]
    async fn reset_head_l1_origin_after_reorg_skips_when_batch_mapping_missing() {
        let l1_asserter = Asserter::new();
        let l2_auth_asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_asserters(
                l1_asserter.clone(),
                Asserter::new(),
                l2_auth_asserter.clone(),
                Address::ZERO,
            ),
            ..build_syncer().await
        };

        let core_state = sample_core_state(100);
        let encoded_core_state = Bytes::from(getCoreStateCall::abi_encode_returns(&core_state));
        l1_asserter.push_success(&encoded_core_state);
        l2_auth_asserter.push_success(&Option::<U256>::None);

        syncer.reset_head_l1_origin_after_reorg(1_234).await;

        // No set_head_l1_origin call should be queued: missing mapping is a best-effort skip.
        assert!(l1_asserter.read_q().is_empty());
        assert!(l2_auth_asserter.read_q().is_empty());
    }

    #[test]
    fn resume_head_resolution_requires_checkpoint_state_in_checkpoint_mode() {
        let err = resolve_resume_head_block_number(true, None, Some(100), Some(99))
            .expect_err("checkpoint mode should require checkpoint resume state");
        assert!(matches!(err, SyncError::MissingCheckpointResumeHead));

        let resolved = resolve_resume_head_block_number(true, Some(420), None, None)
            .expect("checkpoint resume head should be used when present");
        assert_eq!(resolved, (420, "checkpoint-synced head"));
    }

    #[test]
    fn resume_head_resolution_requires_head_l1_origin_without_checkpoint() {
        let err = resolve_resume_head_block_number(false, Some(999), None, None)
            .expect_err("non-checkpoint mode should require head_l1_origin");
        assert!(matches!(err, SyncError::MissingHeadL1OriginResume));

        let resolved = resolve_resume_head_block_number(false, Some(999), Some(64), Some(80))
            .expect("head_l1_origin should drive resume when rpc head is not lower");
        assert_eq!(resolved, (64, "local head_l1_origin"));

        let resolved = resolve_resume_head_block_number(false, None, None, Some(0))
            .expect("genesis fallback when rpc reports block 0 and origin is missing");
        assert_eq!(resolved, (0, "genesis fallback (head_l1_origin unavailable)"));
    }

    #[test]
    fn resume_head_resolution_prefers_lower_non_zero_rpc_over_origin() {
        let resolved = resolve_resume_head_block_number(false, None, Some(64), Some(32))
            .expect("lower non-zero rpc block number should win");
        assert_eq!(resolved, (32, "lower rpc block number (instead of local head_l1_origin)"));

        let resolved = resolve_resume_head_block_number(false, None, Some(64), Some(0))
            .expect("zero rpc block number must not override origin");
        assert_eq!(resolved, (64, "local head_l1_origin"));
    }

    #[test]
    fn resume_head_resolution_falls_back_to_origin_when_rpc_missing() {
        let resolved = resolve_resume_head_block_number(false, None, Some(64), None)
            .expect("missing rpc block number should fall back to local origin");
        assert_eq!(resolved, (64, "local head_l1_origin"));
    }

    // -- resolve_target_with_optional_finalization tests --

    #[test]
    fn without_finalization_resets_to_zero_target() {
        let (target, safe) = resolve_target_with_optional_finalization(0, None);
        assert_eq!(target, 0);
        assert_eq!(safe, 0);

        // Even with a non-zero resume, no finalization resets both to 0.
        let (target, safe) = resolve_target_with_optional_finalization(5, None);
        assert_eq!(target, 0);
        assert_eq!(safe, 0);
    }

    #[test]
    fn with_finalization_target_is_bounded_by_finalized_safe() {
        let (target, safe) = resolve_target_with_optional_finalization(120, Some(90));
        assert_eq!(target, 90);
        assert_eq!(safe, 90);
    }

    #[test]
    fn with_finalization_target_keeps_resume_when_behind() {
        let (target, safe) = resolve_target_with_optional_finalization(50, Some(120));
        assert_eq!(target, 50);
        assert_eq!(safe, 120);
    }

    #[test]
    fn reconnect_start_rewinds_to_finalized_when_finalized_is_behind_last_seen() {
        let reconnect_start = resolve_reconnect_start_block(120, Some(80), 10);
        assert_eq!(reconnect_start, 80);
    }

    #[test]
    fn reconnect_start_keeps_one_block_overlap_when_finalized_is_ahead() {
        let reconnect_start = resolve_reconnect_start_block(120, Some(240), 10);
        assert_eq!(reconnect_start, 119);
    }

    #[test]
    fn reconnect_start_falls_back_to_startup_anchor_without_finalization() {
        let reconnect_start = resolve_reconnect_start_block(120, None, 10);
        assert_eq!(reconnect_start, 10);
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn reconnect_start_block_retries_rpc_failures_until_finalized_header_resolves() {
        let retries_before = DriverMetrics::event_sync_reconnect_anchor_retries_total().get();
        let asserter = Asserter::new();
        asserter.push_failure_msg("connection refused");
        push_geth_server_error(&asserter, "internal error");
        asserter.push_success(&l1_block_at(80, B256::from([8u8; 32]), B256::ZERO));

        let (rpc, recorded_requests) = mock_client_with_recording_l1(asserter.clone());
        let syncer = EventSyncer { rpc, ..build_syncer().await };
        let mut l1_finality_seen = false;
        let reconnect_start = {
            let pending = syncer.reconnect_start_block(120, 10, &mut l1_finality_seen);
            tokio::pin!(pending);

            for _ in 0..2 {
                assert!(
                    timeout(Duration::from_millis(100), &mut pending).await.is_err(),
                    "an L1 RPC failure must keep the reconnect anchor pending, not rewind it",
                );
                tokio::time::advance(syncer.cfg.retry_interval).await;
            }
            timeout(Duration::from_millis(100), &mut pending)
                .await
                .expect("the retry should resolve once L1 serves the finalized header")
        };

        assert_eq!(
            reconnect_start, 80,
            "reconnect must rewind to finalized, not the startup anchor"
        );
        assert!(l1_finality_seen, "a served finalized header must record that L1 has finality");
        assert!(
            DriverMetrics::event_sync_reconnect_anchor_retries_total().get() >= retries_before + 2,
            "each failed lookup must be counted"
        );
        assert!(asserter.read_q().is_empty(), "every retry must re-read the finalized header");

        let recorded_requests =
            recorded_requests.lock().expect("recording lock should not be poisoned");
        let header_params = recorded_requests
            .iter()
            .filter(|request| request.method == "eth_getBlockByNumber")
            .map(|request| {
                request.params.as_deref().expect("eth_getBlockByNumber should carry params")
            })
            .collect::<Vec<_>>();
        assert_eq!(header_params.len(), 3, "one finalized header lookup per attempt");
        assert!(
            header_params.iter().all(|params| params.contains("\"finalized\"")),
            "every reconnect lookup must use the finalized tag"
        );
        assert!(
            recorded_requests.iter().all(|request| request.method != "eth_call"),
            "reconnect must not read historical state"
        );
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn reconnect_start_block_uses_startup_anchor_when_geth_has_no_finalized_block() {
        let asserter = Asserter::new();
        push_geth_server_error(&asserter, crate::sync::FINALIZED_BLOCK_NOT_FOUND);
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let mut l1_finality_seen = false;

        let reconnect_start = timeout(
            Duration::from_millis(100),
            syncer.reconnect_start_block(120, 10, &mut l1_finality_seen),
        )
        .await
        .expect("a chain without finality must not wait for a retry");

        assert_eq!(reconnect_start, 10);
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn reconnect_start_block_uses_startup_anchor_when_reth_returns_null_finalized() {
        let asserter = Asserter::new();
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let mut l1_finality_seen = false;

        let reconnect_start = timeout(
            Duration::from_millis(100),
            syncer.reconnect_start_block(120, 10, &mut l1_finality_seen),
        )
        .await
        .expect("a chain without finality must not wait for a retry");

        assert_eq!(reconnect_start, 10);
    }

    #[test_log::test(tokio::test(start_paused = true))]
    async fn reconnect_start_block_keeps_one_block_overlap_when_finalized_is_ahead() {
        let asserter = Asserter::new();
        asserter.push_success(&l1_block_at(240, B256::from([2u8; 32]), B256::ZERO));
        let syncer =
            EventSyncer { rpc: mock_client_with_l1_asserter(asserter), ..build_syncer().await };
        let mut l1_finality_seen = true;

        let reconnect_start = timeout(
            Duration::from_millis(100),
            syncer.reconnect_start_block(120, 10, &mut l1_finality_seen),
        )
        .await
        .expect("a served finalized header must not wait for a retry");

        assert_eq!(reconnect_start, 119);
    }

    /// Geth drops its finalized marker while repairing the head after an unclean restart and
    /// answers "finalized block not found" until it catches up. That is not a fresh chain, so
    /// reconnect must wait for finality to return instead of rewinding to the startup anchor.
    #[test_log::test(tokio::test(start_paused = true))]
    async fn reconnect_start_block_retries_missing_finalized_after_l1_reported_finality() {
        let retries_before = DriverMetrics::event_sync_reconnect_anchor_retries_total().get();
        let asserter = Asserter::new();
        push_geth_server_error(&asserter, crate::sync::FINALIZED_BLOCK_NOT_FOUND);
        asserter.push_success(&Option::<RpcBlock<TxEnvelope>>::None);
        asserter.push_success(&l1_block_at(80, B256::from([8u8; 32]), B256::ZERO));
        let syncer = EventSyncer {
            rpc: mock_client_with_l1_asserter(asserter.clone()),
            ..build_syncer().await
        };
        let mut l1_finality_seen = true;

        let reconnect_start = {
            let pending = syncer.reconnect_start_block(120, 10, &mut l1_finality_seen);
            tokio::pin!(pending);

            for _ in 0..2 {
                assert!(
                    timeout(Duration::from_millis(100), &mut pending).await.is_err(),
                    "a finalized block that disappeared must keep the reconnect anchor pending",
                );
                tokio::time::advance(syncer.cfg.retry_interval).await;
            }
            timeout(Duration::from_millis(100), &mut pending)
                .await
                .expect("the retry should resolve once L1 reports finality again")
        };

        assert_eq!(reconnect_start, 80);
        assert!(
            DriverMetrics::event_sync_reconnect_anchor_retries_total().get() >= retries_before + 2,
            "each missing-finality lookup must be counted"
        );
        assert!(asserter.read_q().is_empty(), "every retry must re-read the finalized header");
    }

    /// An unreachable L1 (connection refused, timeout) surfaces as a transport error without a
    /// JSON-RPC payload; this is what the 2026-10-26 Hoodi L1 restart produced.
    #[test_log::test(tokio::test(start_paused = true))]
    async fn reconnect_start_block_retries_transport_errors_until_l1_answers() {
        let asserter = Asserter::new();
        let syncer = EventSyncer {
            rpc: mock_client_with_l1_asserter(asserter.clone()),
            ..build_syncer().await
        };
        let mut l1_finality_seen = true;

        let reconnect_start = {
            let pending = syncer.reconnect_start_block(120, 10, &mut l1_finality_seen);
            tokio::pin!(pending);

            // An empty asserter queue makes the mock transport fail without a JSON-RPC payload.
            assert!(
                timeout(Duration::from_millis(100), &mut pending).await.is_err(),
                "a transport failure must keep the reconnect anchor pending, not rewind it",
            );
            asserter.push_success(&l1_block_at(80, B256::from([8u8; 32]), B256::ZERO));
            tokio::time::advance(syncer.cfg.retry_interval).await;
            timeout(Duration::from_millis(100), &mut pending)
                .await
                .expect("the retry should resolve once L1 answers")
        };

        assert_eq!(reconnect_start, 80);
    }

    // -- resolve_missing_batch_mapping_fallback tests --

    #[test]
    fn missing_batch_mapping_uses_resume_head_for_resume_proposal() {
        assert_eq!(
            resolve_missing_batch_mapping_fallback(18_058, 18_058),
            MissingBatchMappingFallback::UseResumeHead
        );
    }

    #[test]
    fn missing_batch_mapping_replays_from_activation_for_rewound_target() {
        assert_eq!(
            resolve_missing_batch_mapping_fallback(18_045, 18_058),
            MissingBatchMappingFallback::ReplayFromActivation
        );
    }

    #[test]
    fn missing_batch_mapping_uses_resume_head_for_genesis_target() {
        assert_eq!(
            resolve_missing_batch_mapping_fallback(0, 0),
            MissingBatchMappingFallback::UseResumeHead
        );
    }

    #[test]
    fn missing_batch_mapping_replays_from_activation_for_zero_target_with_nonzero_resume() {
        assert_eq!(
            resolve_missing_batch_mapping_fallback(0, 7),
            MissingBatchMappingFallback::ReplayFromActivation
        );
    }
}
