//! Polling loop: collect a batch, prove it, recheck it and land it. No state outlives the
//! process; after a restart the next batch is rebuilt from L1.

use crate::{
    batch::BatchSource,
    config::BatchPolicy,
    error::{LanderError, Result},
    l1::LandingSource,
    metrics::LanderMetrics,
    proof::{ProofError, ProofProvider, ProofRequest},
    tx::LandingSender,
    types::{LandingSnapshot, PreparedBatch},
};
use alloy_primitives::{B256, Bytes, U256};
use std::{sync::Arc, time::Duration};
use tokio::time::{Instant, timeout};

/// L1 blocks between rebuilds after the prover cancels a request: about one epoch, after which
/// the finalized reference has normally moved.
const CANCELLED_HOLD_BLOCKS: u64 = 32;

/// Runtime deadlines and confirmation depth; the transaction manager has its own send policy.
#[derive(Clone, Copy, Debug)]
pub struct RunnerConfig {
    /// Minimum complete-prefix size or maximum first-backlog wait before preparing a batch.
    pub batch_policy: BatchPolicy,
    /// Normal polling interval, including idle waits.
    pub poll_interval: Duration,
    /// One proof-provider invocation's deadline.
    pub proof_timeout: Duration,
    /// Upper bound of exponential transport retry delay.
    pub retry_max_delay: Duration,
    /// Required canonical depth of a landing, counting its own block as one.
    pub confirmations: u64,
}

impl RunnerConfig {
    /// Refuse unbounded or zero-duration loops.
    pub fn validate(&self) -> Result<()> {
        self.batch_policy.validate()?;
        if self.poll_interval.is_zero() ||
            self.proof_timeout.is_zero() ||
            self.retry_max_delay < self.poll_interval ||
            self.confirmations == 0
        {
            return Err(LanderError::Configuration(
                "runner requires nonzero deadlines and confirmations and retry cap >= poll interval"
                    .into(),
            ));
        }
        Ok(())
    }
}

/// Observable outcome of one step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StepOutcome {
    /// No complete batch is available yet.
    Waiting,
    /// The batch became obsolete before or while landing; the next step rebuilds it.
    Rebuild,
    /// One landing succeeded at the confirmation depth.
    Settled,
}

/// Exact checkpoint a batch wait is measured against.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct CheckpointId {
    /// Inbox recovery generation; recovery cannot inherit an earlier checkpoint's wait.
    generation: u64,
    /// Checkpoint height.
    height: u64,
    /// Checkpoint block hash; a same-height competing block is a different checkpoint.
    hash: B256,
}

impl CheckpointId {
    /// The checkpoint a coherent snapshot reads.
    fn of(snapshot: &LandingSnapshot) -> Self {
        Self {
            generation: snapshot.generation,
            height: snapshot.checkpoint_height,
            hash: snapshot.checkpoint_hash,
        }
    }
}

/// A prepared batch and, once obtained, its proof.
struct Job {
    /// The batch.
    request: ProofRequest,
    /// Its proof, once the provider returned it.
    proof: Option<Bytes>,
}

/// Requests the prover cancelled from one checkpoint; resubmitting one hits the same task.
#[derive(Debug)]
struct Cancelled {
    /// The checkpoint they were built from.
    checkpoint: CheckpointId,
    /// Their statements; a rebuilt batch with one of them is not submitted.
    statements: Vec<B256>,
    /// The L1 block of the last cancellation or rebuild attempt.
    at: u64,
}

/// Independently runnable lander.
pub struct Runner {
    /// Batch builder: I/O-free validation plus bounded collectors.
    batches: Arc<dyn BatchSource>,
    /// Coherent checkpoint/ref ancestry source.
    l1: Arc<dyn LandingSource>,
    /// Sends a landing and waits for its receipt.
    sender: Arc<dyn LandingSender>,
    /// Proof backend: dummy or Raiko2.
    proofs: Arc<dyn ProofProvider>,
    /// The batch being proved, landed or confirmed, kept across temporary failures.
    job: Option<Job>,
    /// The L1 block (number, hash) holding the landing being confirmed ([`Self::confirm`]): the
    /// receipt's, or the first snapshot block that shows it.
    landed_at: Option<(u64, B256)>,
    /// Cancelled requests at the latest such checkpoint; rebuilt at most every
    /// [`CANCELLED_HOLD_BLOCKS`] and submitted only with a new statement.
    cancelled: Option<Cancelled>,
    /// Checkpoint and monotonic start of this process's first backlog observation there.
    waiting: Option<(CheckpointId, Instant)>,
    /// Latest refusal at this checkpoint. Rebuild only a shorter authenticated prefix.
    oversized: Option<(CheckpointId, usize)>,
    /// Terminal height of the last landing this process settled.
    landed: Option<u64>,
    /// Time bounds.
    config: RunnerConfig,
}

impl Runner {
    /// Validate the configuration; nothing is read or sent here.
    pub fn new(
        batches: Arc<dyn BatchSource>,
        l1: Arc<dyn LandingSource>,
        sender: Arc<dyn LandingSender>,
        proofs: Arc<dyn ProofProvider>,
        config: RunnerConfig,
    ) -> Result<Self> {
        config.validate()?;
        Ok(Self {
            batches,
            l1,
            sender,
            proofs,
            job: None,
            landed_at: None,
            cancelled: None,
            waiting: None,
            oversized: None,
            landed: None,
            config,
        })
    }

    /// Run until dropped or a fatal error; with [`BatchSource::land_to`], until a landing that
    /// ended there settles.
    pub async fn run(&mut self) -> Result<()> {
        let exact = self.batches.land_to();
        let mut retry_delay = self.config.poll_interval;
        loop {
            match self.step().await {
                Ok(outcome) => {
                    retry_delay = self.config.poll_interval;
                    if outcome == StepOutcome::Settled && exact.is_some() && self.landed == exact {
                        tracing::info!(land_to = exact, "lander exact landing settled; exiting");
                        return Ok(());
                    }
                    tokio::time::sleep(self.poll_delay()).await;
                }
                Err(error) if error.is_retryable() => {
                    LanderMetrics::retry(&error);
                    if let LanderError::UnsupportedRuleset { rules } = &error {
                        tracing::warn!(
                            rules,
                            retry_seconds = retry_delay.as_secs_f64(),
                            "lander preparation paused; software upgrade required"
                        );
                    } else {
                        tracing::warn!(%error, retry_seconds=retry_delay.as_secs_f64(), "lander retrying classified temporary failure");
                    }
                    tokio::time::sleep(retry_delay).await;
                    retry_delay = retry_delay.saturating_mul(2).min(self.config.retry_max_delay);
                }
                Err(error) => return Err(error),
            }
        }
    }

    /// Poll no later than a pending backlog deadline, retaining ordinary polling once it expires.
    fn poll_delay(&self) -> Duration {
        if let Some((_, started)) = self.waiting {
            let remaining = self.config.batch_policy.max_wait.saturating_sub(started.elapsed());
            if !remaining.is_zero() {
                return self.config.poll_interval.min(remaining);
            }
        }
        self.config.poll_interval
    }

    /// Collect, prove, recheck and land one batch. The batch and proof survive a temporary
    /// failure, so a retry neither rebuilds nor reproves it.
    pub async fn step(&mut self) -> Result<StepOutcome> {
        let snapshot = self.l1.snapshot().await?;
        self.reconcile_checkpoint(&snapshot);
        self.batches.validate_checkpoint(&snapshot).await?;
        let l1_block = snapshot.l1_block_number;
        tracing::debug!(
            landed_height = snapshot.checkpoint_height,
            l1_height = snapshot.l1_block_number,
            "lander coherent checkpoint"
        );
        if let Some(outcome) = self.confirm(&snapshot).await? {
            return Ok(outcome);
        }
        let mut job = match self.job.take() {
            Some(job) => match self.current(&snapshot, &job.request.batch).await {
                Ok(true) => job,
                Ok(false) => return Ok(StepOutcome::Rebuild),
                Err(error) => {
                    self.job = Some(job);
                    return Err(error);
                }
            },
            None => {
                let checkpoint = CheckpointId::of(&snapshot);
                if self.cancelled.as_ref().is_some_and(|held| {
                    held.checkpoint == checkpoint &&
                        l1_block < held.at.saturating_add(CANCELLED_HOLD_BLOCKS)
                }) {
                    return Ok(StepOutcome::Waiting);
                }
                let Some(request) = self.prepare(snapshot).await? else {
                    return Ok(StepOutcome::Waiting);
                };
                let statement = request.batch.statement_hash;
                if let Some(held) =
                    self.cancelled.as_mut().filter(|held| held.checkpoint == checkpoint) &&
                    held.statements.contains(&statement)
                {
                    tracing::warn!(%statement,
                        "lander rebuilt a batch the prover cancelled; waiting for a new reference or range");
                    held.at = l1_block;
                    return Ok(StepOutcome::Waiting);
                }
                Job { request, proof: None }
            }
        };
        let outcome = self.prove_and_land(&mut job, l1_block).await;
        if outcome.is_err() || self.landed_at.is_some() {
            self.job = Some(job);
        }
        outcome
    }

    /// Confirm a landing at `confirmations` depth: the job's, by its receipt or once its end is
    /// the checkpoint, or with `--land-to` any landing that ended there on the settled history,
    /// whoever sent it and whenever. `None` while the snapshot shows none, so the job goes on; a
    /// reorged one is sent again.
    async fn confirm(&mut self, snapshot: &LandingSnapshot) -> Result<Option<StepOutcome>> {
        let (end, here) = if let Some(end) = self.batches.land_to() {
            (end, crate::l1::landed(&*self.l1, snapshot, end).await?)
        } else if let Some(job) = &self.job {
            let batch = &job.request.batch;
            (crate::types::protocol_u48(batch.input.lastHeight)?, ends_at(snapshot, batch)?)
        } else {
            return Ok(None);
        };
        if !here {
            // A reorg took the landing, a rollback voided it without one, or, for a job, a later
            // landing passed its end; its recorded block no longer counts.
            if self.landed_at.take().is_some() {
                tracing::warn!(landed_height = end, "lander landing no longer shows on L1");
            }
            return Ok(None);
        }
        // The first still-canonical of the recorded block and the snapshot's block counts, so a
        // new branch landing the same end counts from its own block. A rollback that lands the
        // same end again between two polls keeps the old count; export checks finality itself.
        let snapshot_block = (snapshot.l1_block_number, snapshot.l1_block_hash);
        let mut landed_at = None;
        for (number, hash) in self.landed_at.into_iter().chain([snapshot_block]) {
            // A block above the head left with a reorg; the RPC would not find it.
            if number <= snapshot.l1_block_number && self.l1.canonical_hash(number).await? == hash {
                landed_at = Some((number, hash));
                break;
            }
            tracing::warn!(block_number = number, "lander landing was reorganized out");
        }
        self.landed_at = landed_at;
        let Some((number, _)) = landed_at else {
            // The snapshot that shows the landing is itself no longer canonical.
            return Err(LanderError::Temporary("L1 snapshot was reorganized; retrying".into()));
        };
        if snapshot.l1_block_number.saturating_add(1) <
            number.saturating_add(self.config.confirmations)
        {
            return Ok(Some(StepOutcome::Waiting));
        }
        // The depth counts up to the snapshot's block, which must still be canonical too.
        if self.l1.canonical_hash(snapshot.l1_block_number).await? != snapshot.l1_block_hash {
            return Err(LanderError::Temporary("L1 snapshot was reorganized; retrying".into()));
        }
        self.job = None;
        self.landed_at = None;
        Ok(Some(self.settle(end)))
    }

    /// Record a settled landing ending at `last`.
    fn settle(&mut self, last: u64) -> StepOutcome {
        self.landed = Some(last);
        tracing::info!(landed_height = last, "lander landing settled");
        StepOutcome::Settled
    }

    /// Observe the backlog and build a batch once the collection threshold is reached.
    async fn prepare(&mut self, snapshot: LandingSnapshot) -> Result<Option<ProofRequest>> {
        // An exact end (`--land-to`) ignores the collection threshold and wait.
        let exact = self.batches.land_to().is_some();
        // The initial request already satisfied the collection policy. Waiting for more
        // blocks cannot help it fit. Confirm competing progress before declaring failure.
        if let Some((checkpoint, rejected)) = self.oversized {
            if exact || rejected <= 1 {
                let constraint = if exact { "--land-to fixes the end" } else { "single block" };
                return Err(LanderError::Capacity(format!(
                    "prover refused {rejected} blocks above checkpoint {} ({constraint})",
                    checkpoint.height
                )));
            }
            let limit = rejected / 2;
            let Some(request) = self.batches.prepare_limited(snapshot, limit).await? else {
                return Ok(None);
            };
            if request.batch.blocks.is_empty() || request.batch.blocks.len() > limit {
                return Err(LanderError::Capacity(
                    "batch source did not honor the proof cap".into(),
                ));
            }
            return Ok(Some(self.ready(request, "proof-capacity")));
        }
        let preview = self.batches.observe(&snapshot).await?;
        let observation = preview.observation;
        if observation.decided_height <= snapshot.checkpoint_height {
            self.clear_wait();
            return Ok(None);
        }
        self.start_wait(&snapshot);
        let elapsed = self.wait_elapsed();
        tracing::debug!(
            decided_height = observation.decided_height,
            publishable_blocks = observation.publishable_blocks,
            wait_seconds = elapsed.as_secs_f64(),
            minimum_blocks = self.config.batch_policy.min_blocks,
            maximum_wait_seconds = self.config.batch_policy.max_wait.as_secs_f64(),
            "lander observing batch backlog"
        );
        if observation.publishable_blocks == 0 ||
            (!exact &&
                observation.publishable_blocks < self.config.batch_policy.min_blocks &&
                elapsed < self.config.batch_policy.max_wait &&
                !observation.force_back_pressure)
        {
            return Ok(None);
        }
        let Some(request) = self.batches.prepare_observed(snapshot, preview).await? else {
            self.clear_wait();
            return Ok(None);
        };
        let elapsed = self.wait_elapsed();
        if !exact &&
            request.batch.blocks.len() < self.config.batch_policy.min_blocks &&
            elapsed < self.config.batch_policy.max_wait &&
            !observation.force_back_pressure
        {
            // The decided tip can regress between observation and full construction.
            return Ok(None);
        }
        let trigger = if exact {
            "land-to"
        } else if observation.force_back_pressure {
            "back-pressure"
        } else if request.batch.blocks.len() >= self.config.batch_policy.min_blocks {
            "minimum"
        } else {
            "timeout"
        };
        Ok(Some(self.ready(request, trigger)))
    }

    /// Record the complete batch selected for submission, including capacity retries.
    fn ready(&mut self, request: ProofRequest, trigger: &'static str) -> ProofRequest {
        let batch = &request.batch;
        tracing::info!(
            trigger,
            statement = %batch.statement_hash,
            batch_blocks = batch.blocks.len(),
            blob_count = batch.blobs.versioned_hashes.len(),
            wait_seconds = self.wait_elapsed().as_secs_f64(),
            "lander batch collection threshold reached; requesting a proof"
        );
        LanderMetrics::batch(
            batch.blocks.len(),
            batch.blobs.versioned_hashes.len(),
            batch.blobs.payload_bytes,
        );
        self.clear_wait();
        request
    }

    /// Prove the job unless it holds its proof, then land it; later steps confirm the landing.
    async fn prove_and_land(&mut self, job: &mut Job, l1_block: u64) -> Result<StepOutcome> {
        let proof = match &job.proof {
            Some(proof) => proof.clone(),
            None => {
                let proved = timeout(self.config.proof_timeout, self.proofs.prove(&job.request))
                    .await
                    .map_err(|_| {
                        LanderError::Temporary("proof provider deadline exceeded".into())
                    })?;
                let proof = match proved {
                    Ok(proof) => proof,
                    Err(ProofError::Cancelled(reason)) => {
                        let batch = &job.request.batch;
                        tracing::warn!(%reason, hold_blocks = CANCELLED_HOLD_BLOCKS,
                            "lander batch cancelled by the prover; rebuilding with a new reference or range");
                        let checkpoint = CheckpointId::of(&batch.snapshot);
                        match &mut self.cancelled {
                            Some(held) if held.checkpoint == checkpoint => {
                                held.statements.push(batch.statement_hash);
                                held.at = l1_block;
                            }
                            cancelled => {
                                *cancelled = Some(Cancelled {
                                    checkpoint,
                                    statements: vec![batch.statement_hash],
                                    at: l1_block,
                                });
                            }
                        }
                        return Ok(StepOutcome::Rebuild);
                    }
                    Err(ProofError::ResourceLimit) => {
                        let batch = &job.request.batch;
                        let blocks = batch.blocks.len();
                        tracing::warn!(statement = %batch.statement_hash, blocks,
                            "prover refused the batch due to a resource limit");
                        self.oversized = Some((CheckpointId::of(&batch.snapshot), blocks));
                        return Ok(StepOutcome::Rebuild);
                    }
                    Err(ProofError::Temporary(reason)) => {
                        return Err(LanderError::Temporary(reason))
                    }
                    Err(ProofError::Rejected(reason)) => {
                        return Err(LanderError::Safety(format!(
                            "proof provider rejected immutable job: {reason}"
                        )));
                    }
                };
                job.proof = Some(proof.clone());
                // Proving takes time: recheck the checkpoint and reference before paying.
                if !self.current(&self.l1.snapshot().await?, &job.request.batch).await? {
                    return Ok(StepOutcome::Rebuild);
                }
                proof
            }
        };
        let batch = &job.request.batch;
        let receipt = match self.sender.land(batch, &proof).await {
            Ok(receipt) => receipt,
            // The checkpoint can advance between the recheck and gas estimation; only a
            // rejection of a still-current batch stops the lander.
            Err(error @ LanderError::Reverted(_)) => {
                return if self.current(&self.l1.snapshot().await?, batch).await? {
                    Err(error)
                } else {
                    Ok(StepOutcome::Rebuild)
                };
            }
            Err(error) => return Err(error),
        };
        if !receipt.success {
            // Estimation passed, so the state changed before inclusion; a deterministic failure
            // would stop at estimation next time.
            tracing::warn!(transaction_hash=%receipt.transaction_hash, block_number=receipt.block_number,
                "lander landing reverted after estimation; rebuilding");
            return Ok(StepOutcome::Rebuild);
        }
        tracing::info!(transaction_hash=%receipt.transaction_hash, block_number=receipt.block_number,
            "lander landing mined");
        if self.config.confirmations > 1 {
            self.landed_at = Some((receipt.block_number, receipt.block_hash));
            return Ok(StepOutcome::Waiting);
        }
        Ok(self.settle(crate::types::protocol_u48(batch.input.lastHeight)?))
    }

    /// Whether the batch still lands on `snapshot`: the checkpoint is on its range and its
    /// reference is still canonical and usable.
    async fn current(&self, snapshot: &LandingSnapshot, batch: &PreparedBatch) -> Result<bool> {
        if !overlapping_frontier(snapshot, batch)? {
            return Ok(false);
        }
        let number = crate::types::protocol_u48(batch.input.l1ReferenceBlockNumber)?;
        match self.l1.validate_reference(snapshot, number, batch.reference_hash()?).await {
            Ok(()) => Ok(true),
            Err(LanderError::Stale(_)) => Ok(false),
            Err(error) => Err(error),
        }
    }

    /// Do not transfer waits or backend limitations to a different checkpoint.
    fn reconcile_checkpoint(&mut self, snapshot: &LandingSnapshot) {
        let current = CheckpointId::of(snapshot);
        if self.waiting.is_some_and(|(checkpoint, _)| checkpoint != current) {
            self.clear_wait();
        }
        if self.oversized.is_some_and(|(checkpoint, _)| checkpoint != current) {
            self.oversized = None;
        }
    }

    /// Start the wait at this process's first backlog observation at the current checkpoint.
    fn start_wait(&mut self, snapshot: &LandingSnapshot) {
        self.waiting.get_or_insert_with(|| (CheckpointId::of(snapshot), Instant::now()));
    }

    /// Age of the current wait, zero when none is running.
    fn wait_elapsed(&self) -> Duration {
        self.waiting.map_or(Duration::ZERO, |(_, started)| started.elapsed())
    }

    /// Clear a completed or replaced backlog timer.
    fn clear_wait(&mut self) {
        self.waiting = None;
    }
}

/// Whether the snapshot's checkpoint is the batch's end, in the batch's generation.
fn ends_at(snapshot: &LandingSnapshot, batch: &PreparedBatch) -> Result<bool> {
    Ok(snapshot.generation == batch.snapshot.generation &&
        snapshot.checkpoint_height == crate::types::protocol_u48(batch.input.lastHeight)? &&
        snapshot.checkpoint_hash == batch.input.lastBlockHash &&
        snapshot.checkpoint_comet_hash == batch.input.lastCometHash)
}

/// Whether checkpoint c (`current`) still lies on the batch's range from p (`prepared`):
/// same generation and `p <= c < lastHeight`. An interior c must equal the cut leaf at index
/// c - p - 1, as the Inbox checks.
fn overlapping_frontier(
    current: &LandingSnapshot,
    batch: &crate::types::PreparedBatch,
) -> Result<bool> {
    let prepared = &batch.snapshot;
    if current.generation != prepared.generation ||
        current.checkpoint_height < prepared.checkpoint_height ||
        U256::from(current.checkpoint_height) >= batch.input.lastHeight
    {
        return Ok(false);
    }
    if current.genesis != prepared.genesis || current.config_hash != prepared.config_hash {
        return Err(LanderError::Safety("landing genesis/config identity changed".into()));
    }
    if current.checkpoint_height == prepared.checkpoint_height {
        if current.checkpoint_hash != prepared.checkpoint_hash ||
            current.checkpoint_comet_hash != prepared.checkpoint_comet_hash
        {
            return Err(LanderError::Safety(
                "landing parent identity changed at the same height".into(),
            ));
        }
    } else {
        let index = current.checkpoint_height - prepared.checkpoint_height - 1;
        let leaf = crate::statement::cut_leaf(
            current.checkpoint_height,
            current.checkpoint_hash,
            current.checkpoint_comet_hash,
        );
        if batch.leaves.get(index as usize) != Some(&leaf) {
            return Err(LanderError::Safety(
                "overlapping checkpoint contradicts immutable cut leaf".into(),
            ));
        }
    }
    Ok(true)
}

#[cfg(test)]
#[path = "test_utils/runtime_runner.rs"]
mod tests;
