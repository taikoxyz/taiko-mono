//! Polling loop: collect a batch, prove it, recheck it and land it. No state outlives the
//! process; after a restart the next batch is rebuilt from L1.

use std::{sync::Arc, time::Duration};

use alloy_primitives::{B256, Bytes};
use tokio::time::{Instant, timeout};

use crate::{
    batch::BatchBuilder,
    error::{LanderError, Result},
    l1::{LandingSource, landed},
    metrics::LanderMetrics,
    proof::{ProofError, ProofProvider},
    statement::cut_leaf,
    tx::LandingSender,
    types::{LandingSnapshot, PreparedBatch},
};

/// Upper bound of the exponential retry delay, unless the poll interval is longer.
pub const MAX_RETRY_DELAY: Duration = Duration::from_secs(30);

/// Collection thresholds, deadlines and confirmation depth; the transaction manager has its own
/// send policy.
#[derive(Clone, Copy, Debug)]
pub struct RunnerConfig {
    /// Decided blocks above the checkpoint that start a batch.
    pub min_blocks: usize,
    /// How long a smaller backlog waits before it starts a batch anyway.
    pub max_wait: Duration,
    /// Normal polling interval, including idle waits.
    pub poll_interval: Duration,
    /// One proof-provider invocation's deadline.
    pub proof_timeout: Duration,
    /// Required canonical depth of a landing, counting its own block as one.
    pub confirmations: u64,
}

/// Observable outcome of one step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StepOutcome {
    /// No batch is due yet, or a landing awaits its confirmations.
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
    /// The checkpoint a snapshot reads.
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
    batch: PreparedBatch,
    /// Its proof, once the provider returned it.
    proof: Option<Bytes>,
}

/// Independently runnable lander.
pub struct Runner {
    /// Batch builder over the Comet and L1 nodes.
    batches: BatchBuilder,
    /// Inbox snapshots and canonical L1 hashes.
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
    /// Checkpoint and monotonic start of this process's first backlog observation there.
    waiting: Option<(CheckpointId, Instant)>,
    /// The checkpoint and size of the last batch the prover found too large; the next one from
    /// that checkpoint has at most half as many blocks.
    oversized: Option<(CheckpointId, usize)>,
    /// Terminal height of the last landing this process settled.
    landed: Option<u64>,
    /// Thresholds and time bounds.
    config: RunnerConfig,
}

impl Runner {
    /// A runner with no batch; nothing is read or sent here.
    pub fn new(
        batches: BatchBuilder,
        l1: Arc<dyn LandingSource>,
        sender: Arc<dyn LandingSender>,
        proofs: Arc<dyn ProofProvider>,
        config: RunnerConfig,
    ) -> Self {
        Self {
            batches,
            l1,
            sender,
            proofs,
            job: None,
            landed_at: None,
            waiting: None,
            oversized: None,
            landed: None,
            config,
        }
    }

    /// Run until dropped or a fatal error; with [`BatchBuilder::land_to`], until a landing that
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
                    tracing::warn!(%error, retry_seconds=retry_delay.as_secs_f64(), "lander retrying classified temporary failure");
                    tokio::time::sleep(retry_delay).await;
                    retry_delay =
                        (retry_delay * 2).min(MAX_RETRY_DELAY.max(self.config.poll_interval));
                }
                Err(error) => return Err(error),
            }
        }
    }

    /// Poll no later than a pending backlog deadline, retaining ordinary polling once it expires.
    fn poll_delay(&self) -> Duration {
        if let Some((_, started)) = self.waiting {
            let remaining = self.config.max_wait.saturating_sub(started.elapsed());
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
        let tip = self.batches.tip(&snapshot).await?;
        tracing::debug!(
            landed_height = snapshot.checkpoint_height,
            decided_height = tip,
            l1_height = snapshot.l1_block_number,
            "lander checkpoint"
        );
        if let Some(outcome) = self.confirm(&snapshot).await? {
            return Ok(outcome);
        }
        let mut job = match self.job.take() {
            Some(job) => match self.current(&snapshot, &job.batch).await {
                Ok(true) => job,
                Ok(false) => return Ok(StepOutcome::Rebuild),
                Err(error) => {
                    self.job = Some(job);
                    return Err(error);
                }
            },
            None => {
                let Some(batch) = self.prepare(snapshot, tip).await? else {
                    return Ok(StepOutcome::Waiting);
                };
                Job { batch, proof: None }
            }
        };
        let outcome = self.prove_and_land(&mut job).await;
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
            (end, landed(&*self.l1, snapshot, end).await?)
        } else if let Some(Job { batch, .. }) = &self.job {
            (batch.last_height(), ends_at(snapshot, batch))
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

    /// Build a batch once enough blocks are decided, the backlog waited long enough, or the
    /// prover refused a larger batch from this checkpoint. `--land-to` ignores the first two.
    async fn prepare(
        &mut self,
        snapshot: LandingSnapshot,
        tip: u64,
    ) -> Result<Option<PreparedBatch>> {
        let exact = self.batches.land_to().is_some();
        let mut max_blocks = usize::MAX;
        let trigger = if let Some((checkpoint, rejected)) = self.oversized {
            // More blocks cannot help the batch fit.
            if exact || rejected <= 1 {
                let constraint = if exact { "--land-to fixes the end" } else { "single block" };
                return Err(LanderError::Capacity(format!(
                    "prover refused {rejected} blocks above checkpoint {} ({constraint})",
                    checkpoint.height
                )));
            }
            max_blocks = rejected / 2;
            "proof-capacity"
        } else if exact {
            "land-to"
        } else {
            let decided = tip.saturating_sub(snapshot.checkpoint_height);
            if decided == 0 {
                self.waiting = None;
                return Ok(None);
            }
            self.waiting.get_or_insert_with(|| (CheckpointId::of(&snapshot), Instant::now()));
            if decided >= self.config.min_blocks as u64 {
                "minimum"
            } else if self.wait_elapsed() >= self.config.max_wait {
                "timeout"
            } else {
                return Ok(None);
            }
        };
        let Some(batch) = self.batches.prepare(snapshot, tip, max_blocks).await? else {
            return Ok(None);
        };
        let (blocks, blobs) = (batch.block_count(), batch.blobs.versioned_hashes.len());
        tracing::info!(
            trigger,
            statement = %batch.statement_hash,
            batch_blocks = blocks,
            blob_count = blobs,
            wait_seconds = self.wait_elapsed().as_secs_f64(),
            "lander batch collection threshold reached; requesting a proof"
        );
        LanderMetrics::batch(blocks, blobs, batch.blobs.payload_bytes);
        self.waiting = None;
        Ok(Some(batch))
    }

    /// Prove the job unless it holds its proof, then land it; later steps confirm the landing.
    async fn prove_and_land(&mut self, job: &mut Job) -> Result<StepOutcome> {
        let batch = &job.batch;
        let proof = match &job.proof {
            Some(proof) => proof.clone(),
            None => {
                let proved =
                    timeout(self.config.proof_timeout, self.proofs.prove(batch)).await.map_err(
                        |_| LanderError::Temporary("proof provider deadline exceeded".into()),
                    )?;
                let proof = match proved {
                    Ok(proof) => proof,
                    Err(ProofError::Cancelled(reason)) => {
                        tracing::warn!(%reason, "lander batch cancelled by the prover; rebuilding");
                        return Ok(StepOutcome::Rebuild);
                    }
                    Err(ProofError::ResourceLimit) => {
                        let blocks = batch.block_count();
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
                if !self.current(&self.l1.snapshot().await?, batch).await? {
                    return Ok(StepOutcome::Rebuild);
                }
                proof
            }
        };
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
        Ok(self.settle(batch.last_height()))
    }

    /// Whether the batch still lands on `snapshot`: the checkpoint is on its range and its
    /// reference is still canonical and usable.
    async fn current(&self, snapshot: &LandingSnapshot, batch: &PreparedBatch) -> Result<bool> {
        if !overlapping_frontier(snapshot, batch)? {
            return Ok(false);
        }
        let number = batch.input.l1ReferenceBlockNumber.to();
        match self.l1.validate_reference(snapshot, number, batch.reference_hash).await {
            Ok(()) => Ok(true),
            Err(LanderError::Stale(_)) => Ok(false),
            Err(error) => Err(error),
        }
    }

    /// Do not transfer waits or backend limitations to a different checkpoint.
    fn reconcile_checkpoint(&mut self, snapshot: &LandingSnapshot) {
        let current = CheckpointId::of(snapshot);
        self.waiting = self.waiting.filter(|(checkpoint, _)| *checkpoint == current);
        self.oversized = self.oversized.filter(|(checkpoint, _)| *checkpoint == current);
    }

    /// Age of the current wait, zero when none is running.
    fn wait_elapsed(&self) -> Duration {
        self.waiting.map_or(Duration::ZERO, |(_, started)| started.elapsed())
    }
}

/// Whether the snapshot's checkpoint is the batch's end, in the batch's generation.
fn ends_at(snapshot: &LandingSnapshot, batch: &PreparedBatch) -> bool {
    snapshot.generation == batch.snapshot.generation &&
        snapshot.checkpoint_height == batch.last_height() &&
        snapshot.checkpoint_hash == batch.input.lastBlockHash &&
        snapshot.checkpoint_comet_hash == batch.input.lastCometHash
}

/// Whether checkpoint c (`current`) still lies on the batch's range from p (`prepared`):
/// same generation and `p <= c < lastHeight`. An interior c must equal the cut leaf at index
/// c - p - 1, as the Inbox checks.
fn overlapping_frontier(current: &LandingSnapshot, batch: &PreparedBatch) -> Result<bool> {
    let prepared = &batch.snapshot;
    if current.generation != prepared.generation ||
        current.checkpoint_height < prepared.checkpoint_height ||
        current.checkpoint_height >= batch.last_height()
    {
        return Ok(false);
    }
    let same = match (current.checkpoint_height - prepared.checkpoint_height).checked_sub(1) {
        None => {
            current.checkpoint_hash == prepared.checkpoint_hash &&
                current.checkpoint_comet_hash == prepared.checkpoint_comet_hash
        }
        Some(index) => {
            batch.leaves[index as usize] ==
                cut_leaf(
                    current.checkpoint_height,
                    current.checkpoint_hash,
                    current.checkpoint_comet_hash,
                )
        }
    };
    if !same {
        return Err(LanderError::Safety(format!(
            "the Inbox landed another block at height {} than the prepared batch holds",
            current.checkpoint_height
        )));
    }
    Ok(true)
}

#[cfg(test)]
mod tests;
