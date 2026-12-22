//! Node-local checkpoint trust: whether the committed chain holds the latest landed checkpoint
//! that the own finalized L1 proves. `etna-comet start` gives CometBFT the validator key only once
//! it does. Never enters the app hash.
//!
//! The app worker looks about once a second. A checkpoint or a generation that contradicts the
//! committed chain is a safety halt; anything missing is a reason to wait.
use std::time::Duration;

use alloy_primitives::{Address, B256};
use serde::{Deserialize, Serialize};
use tokio::time::Instant;

use super::{AbciError, App, ErrorClass, classify, contradiction_halt, within};
use crate::{
    engine::Engine,
    l1::{
        L1Source, RawL1Header, VerifiedStorage,
        layout::{inbox, word_u48},
        verify_account_witness,
    },
    store::AppState,
};

/// The pause after a failed look while the latest known checkpoint stands matched, so an
/// unreachable L1 does not eat the worker's time.
pub const MATCHED_RETRY: Duration = Duration::from_secs(30);

/// One authenticated checkpoint at an immutable own-finalized L1 block.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CheckpointTarget {
    /// Own finalized L1 block number whose Inbox proof authenticated this checkpoint.
    pub l1_number: u64,
    /// Hash of that L1 block's raw header.
    pub l1_hash: B256,
    /// Checkpoint L2 height (slot 253).
    pub height: u64,
    /// Checkpoint L2 block hash (slot 254).
    pub hash: B256,
    /// Comet block ID from the slot 257 record (zero at S); `None` until read.
    pub comet_hash: Option<B256>,
    /// Authenticated recovery generation (slot 251).
    pub generation: u64,
    /// Account whose storage proof authenticated this target.
    pub inbox: Address,
}

/// Local trust phase.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TrustPhase {
    /// This process has authenticated no checkpoint yet.
    Acquiring,
    /// The latest known checkpoint is not found in the committed chain yet.
    CatchingUp,
    /// The committed chain holds the latest known checkpoint.
    Ready,
}

/// The app worker's checkpoint progress in this process.
#[derive(Debug, Default)]
pub(super) struct Trust {
    /// The latest checkpoint the own finalized L1 proved.
    pub(super) target: Option<CheckpointTarget>,
    /// Height of the checkpoint last found in the committed chain.
    matched: Option<u64>,
    /// What the last look still waits for.
    pub(super) reason: Option<String>,
    /// No look before this instant.
    paused_until: Option<Instant>,
}

impl Trust {
    /// The current phase.
    pub(super) fn phase(&self) -> TrustPhase {
        match &self.target {
            None => TrustPhase::Acquiring,
            Some(target) if self.matched == Some(target.height) => TrustPhase::Ready,
            Some(_) => TrustPhase::CatchingUp,
        }
    }

    /// Whether the committed chain holds the latest known checkpoint.
    pub(super) fn is_ready(&self) -> bool {
        self.phase() == TrustPhase::Ready
    }

    /// Makes `latest`, proven at a newer own finalized block, the target. A checkpoint below the
    /// known one means an inconsistent own L1: wait.
    fn adopt(&mut self, mut latest: CheckpointTarget) -> Result<(), AbciError> {
        if let Some(known) = &self.target {
            if latest.height < known.height {
                return Err(AbciError::Trust(format!(
                    "own finalized checkpoint {} is below the known {}; waiting",
                    latest.height, known.height
                )));
            }
            if latest.height == known.height {
                if latest.hash != known.hash {
                    return Err(AbciError::SafetyHalt(
                        "authenticated checkpoint changed at the same height".into(),
                    ));
                }
                latest.comet_hash = known.comet_hash;
            }
        }
        self.target = Some(latest);
        Ok(())
    }

    /// Publishes the trust gauges for a chain committed up to `head`.
    fn publish_metrics(&self, head: u64) {
        use crate::metrics::{AbciMetrics, set_u64};
        AbciMetrics::checkpoint_trust_ready().set(i64::from(self.is_ready()));
        AbciMetrics::checkpoint_trust_phase().set(match self.phase() {
            TrustPhase::Acquiring => 0,
            TrustPhase::CatchingUp => 1,
            TrustPhase::Ready => 2,
        });
        let (l1_number, height) = self.target.as_ref().map_or((0, 0), |t| (t.l1_number, t.height));
        set_u64(AbciMetrics::checkpoint_target_l1(), l1_number);
        set_u64(AbciMetrics::checkpoint_target_l2(), height);
        set_u64(AbciMetrics::checkpoint_distance(), height.saturating_sub(head));
    }
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Looks once at the latest checkpoint and compares it with the committed chain. An
    /// [`ErrorClass::Contradiction`] is returned as a safety halt; any other error becomes the
    /// reason to wait.
    pub(crate) async fn refresh_trust(&mut self) -> Result<(), AbciError> {
        if self.state.is_none() || self.trust.paused_until.is_some_and(|t| Instant::now() < t) {
            return Ok(());
        }
        self.trust.reason = match self.try_trust().await {
            Ok(()) => None,
            Err(error) if classify(&error) == ErrorClass::Contradiction => {
                let error = contradiction_halt(error);
                self.record_fatal_failure(&error);
                return Err(error);
            }
            Err(error) => {
                if self.trust.is_ready() {
                    tracing::warn!(%error, "cannot look for a newer landed checkpoint");
                    self.trust.paused_until = Some(Instant::now() + MATCHED_RETRY);
                }
                Some(error.to_string())
            }
        };
        self.trust.publish_metrics(self.state.as_ref().map_or(0, |state| state.last_height));
        Ok(())
    }

    /// One look: the latest checkpoint, then its comparison with the committed chain unless it is
    /// the matched one.
    async fn try_trust(&mut self) -> Result<(), AbciError> {
        self.observe_latest().await?;
        let (Some(state), Some(target)) = (&self.state, self.trust.target.clone()) else {
            return Ok(());
        };
        if self.trust.is_ready() {
            return Ok(());
        }
        let comet_hash = match target.comet_hash {
            Some(hash) => hash,
            None => self.read_landing(state, &target).await?,
        };
        self.trust.target =
            Some(CheckpointTarget { comet_hash: Some(comet_hash), ..target.clone() });
        // The handshake reconciliation checks a store's execution floor, not this worker.
        if state.execution_floor.is_some() && !self.el_reconciled() {
            return Err(AbciError::Trust("waiting for the startup execution floor check".into()));
        }
        if !self.reconcile_trust_head(state).await? {
            return Err(AbciError::Trust(
                "execution engine is recovering the committed head".into(),
            ));
        }
        if state.last_height < target.height {
            return Err(AbciError::Trust("committed head is below the checkpoint".into()));
        }
        if state.start_height() < target.height && target.height < state.comet_history_floor() {
            return Err(AbciError::Trust(
                "own finalized checkpoint precedes the retained Comet history".into(),
            ));
        }
        self.verify_link(state, &target).await?;
        // No Comet block of this generation exists at its start.
        if target.height != state.start_height() &&
            self.committed_comet_hash(state, target.height)? != comet_hash
        {
            return Err(AbciError::SafetyHalt(format!(
                "committed checkpoint Comet hash mismatch at {}",
                target.height
            )));
        }
        self.verify_fork_time(&state.genesis, target.l1_hash).await?;
        if target.height == state.genesis.genesis_height {
            let header = self.pinned_header(&target).await?;
            self.verify_switch_genesis(&state.genesis, &header).await?;
        }
        self.trust.matched = Some(target.height);
        Ok(())
    }

    /// Authenticates the Inbox's latest checkpoint and generation at the own finalized L1 block,
    /// unless that is the block of the known checkpoint.
    async fn observe_latest(&mut self) -> Result<(), AbciError> {
        let Some(state) = &self.state else { return Ok(()) };
        let number =
            within("trust finalized L1", self.opts.l1_timeout, self.l1.finalized_number()).await?;
        match self.trust.target.as_ref().map(|target| target.l1_number) {
            Some(seen) if seen == number => return Ok(()),
            Some(seen) if number < seen => {
                return Err(AbciError::Trust(format!(
                    "own finalized L1 {number} is below the observed {seen}; waiting"
                )));
            }
            _ => {}
        }
        let anchor = self.own_anchor(number).await?;
        let facts = &anchor.inbox;
        // An empty Inbox before L1_0 means the own L1 lags: retry. At or past L1_0 it is a
        // contradiction, below.
        if facts.last_checkpoint_hash.is_zero() && number < state.genesis.l1_0 {
            return Err(AbciError::Trust(format!(
                "own finalized L1 {number} precedes the Inbox's genesis checkpoint; waiting"
            )));
        }
        if facts.recovery_generation > state.generation {
            return Err(AbciError::Recovery(crate::RecoveryError::Superseded {
                requested: state.generation,
                current: facts.recovery_generation,
            }));
        }
        if facts.recovery_generation < state.generation {
            // Below R the own L1 lags; from R on the generation never decreases.
            if let Some(recovery) = &state.recovery &&
                number < recovery.l1_number
            {
                return Err(AbciError::Trust(format!(
                    "own finalized L1 {number} precedes the recovery block {}; waiting",
                    recovery.l1_number
                )));
            }
            return Err(AbciError::SafetyHalt(
                "own finalized Inbox generation is below this chain's".into(),
            ));
        }
        if facts.last_checkpoint_hash.is_zero() ||
            i64::try_from(facts.last_checkpoint_height).is_err()
        {
            return Err(AbciError::SafetyHalt("invalid finalized Inbox checkpoint/status".into()));
        }
        self.trust.adopt(CheckpointTarget {
            l1_number: number,
            l1_hash: anchor.hash,
            height: facts.last_checkpoint_height,
            hash: facts.last_checkpoint_hash,
            comet_hash: None,
            generation: facts.recovery_generation,
            inbox: self.params.inbox,
        })
    }

    /// Authenticates `target`'s slot 257 record at the L1 block that proved it and
    /// returns its Comet block ID. A contradicting record is a safety halt.
    async fn read_landing(
        &self,
        state: &AppState,
        target: &CheckpointTarget,
    ) -> Result<B256, AbciError> {
        let header = self.pinned_header(target).await?;
        let record_slots = inbox::landing_record_slots(target.height);
        let start_slot = inbox::generation_slots(0)[0];
        let mut slots = record_slots.to_vec();
        slots.push(start_slot);
        let storage = self.prove_inbox(target.l1_number, header.state_root(), &slots).await?;
        let landing = inbox::LandingRecord::decode(
            record_slots.map(|slot| storage.get(slot).expect("verified exact slots")),
        )
        .ok_or_else(|| AbciError::SafetyHalt("invalid checkpoint landing record".into()))?;
        let start_word = storage.get(start_slot).expect("verified generation slot");
        let start_height = word_u48(start_word, 0);
        let is_start = target.height == start_height;
        let retained_start = state.recovery.as_ref().is_some_and(|recovery| {
            target.generation == recovery.generation &&
                target.height == recovery.height &&
                landing.el_hash == recovery.el_hash &&
                landing.comet_hash == recovery.comet_hash &&
                landing.generation < recovery.generation
        });
        if landing.el_hash != target.hash ||
            (landing.generation != target.generation && !retained_start) ||
            start_word >> 48 != alloy_primitives::U256::ZERO ||
            !landing.valid_at(target.height, start_height)
        {
            return Err(AbciError::SafetyHalt("invalid checkpoint landing record".into()));
        }
        if is_start &&
            (state.genesis.genesis_height != start_height ||
                state.genesis.genesis_hash != landing.el_hash)
        {
            return Err(AbciError::SafetyHalt("authenticated Etna start changed".into()));
        }
        Ok(landing.comet_hash)
    }

    /// The Inbox's `slots`, proven at own-L1 block `number` under its `state_root`. A proof that
    /// fails is a safety halt.
    pub(super) async fn prove_inbox(
        &self,
        number: u64,
        state_root: B256,
        slots: &[B256],
    ) -> Result<VerifiedStorage, AbciError> {
        let proof = within(
            "Inbox proof read",
            self.opts.l1_timeout,
            self.l1.account_witness(self.params.inbox, slots, number),
        )
        .await?;
        if proof.address != self.params.inbox {
            return Err(AbciError::SafetyHalt(format!(
                "the own L1's Inbox proof at {number} names another account"
            )));
        }
        verify_account_witness(state_root, &proof, slots).map_err(|error| {
            AbciError::SafetyHalt(format!("the own L1's Inbox proof at {number} fails: {error}"))
        })
    }

    /// The own L1 header at `target`'s block, which must still be the one that proved it.
    async fn pinned_header(&self, target: &CheckpointTarget) -> Result<RawL1Header, AbciError> {
        let header = within(
            "trust pinned L1 header",
            self.opts.l1_timeout,
            self.l1.header(target.l1_number),
        )
        .await?;
        if header.number() != target.l1_number {
            return Err(AbciError::SafetyHalt("trust L1 header has wrong number".into()));
        }
        if header.hash() != target.l1_hash {
            return Err(AbciError::SafetyHalt("checkpoint finalized L1 hash changed".into()));
        }
        Ok(header)
    }

    /// Checks the EL holds the committed head; a missing head gets a forkchoice sync nudge.
    async fn reconcile_trust_head(&self, state: &AppState) -> Result<bool, AbciError> {
        let header = within(
            "trust committed head",
            self.opts.engine_timeout,
            self.engine.header_by_number(state.last_height),
        )
        .await?;
        match header {
            Some(header)
                if header.number == state.last_height &&
                    header.hash_slow() == state.parent.hash =>
            {
                Ok(true)
            }
            Some(_) => Err(AbciError::SafetyHalt(
                "execution engine contradicts durable committed head".into(),
            )),
            None => {
                let verdict = within(
                    "trust committed head sync",
                    self.opts.engine_timeout,
                    self.engine.forkchoice(state.parent.hash, B256::ZERO, B256::ZERO),
                )
                .await?;
                if let crate::engine::PayloadVerdict::Invalid(reason) = verdict {
                    return Err(AbciError::SafetyHalt(format!(
                        "execution engine rejected committed head: {reason}"
                    )));
                }
                // Even VALID is checked through the canonical header on the next bounded pass.
                Ok(false)
            }
        }
    }

    /// Follows parent hashes from the durable head down to the target. Another EL hash there or a
    /// broken ancestry is a safety halt; missing history retries.
    async fn verify_link(
        &self,
        state: &AppState,
        target: &CheckpointTarget,
    ) -> Result<(), AbciError> {
        if state.last_height == target.height && state.parent.hash != target.hash {
            return Err(AbciError::SafetyHalt(format!(
                "durable checkpoint hash mismatch at {}",
                target.height
            )));
        }
        if target.height < state.start_height() {
            return Err(AbciError::SafetyHalt("checkpoint precedes fixed generation start".into()));
        }
        if let Some(recovery) = &state.recovery &&
            target.height == recovery.height &&
            target.hash != recovery.el_hash
        {
            return Err(AbciError::SafetyHalt("checkpoint contradicts retained start".into()));
        }
        let mut expected = state.parent.hash;
        for number in (target.height..=state.last_height).rev() {
            let header = within(
                "trust committed ancestry",
                self.opts.engine_timeout,
                self.engine.header_by_number(number),
            )
            .await?
            .ok_or(AbciError::ElBlockMissing(number))?;
            if header.number != number || header.hash_slow() != expected {
                return Err(AbciError::SafetyHalt(format!(
                    "committed checkpoint ancestry conflicts at {number}"
                )));
            }
            if number == target.height && expected != target.hash {
                return Err(AbciError::SafetyHalt(format!(
                    "committed checkpoint hash mismatch at {number}"
                )));
            }
            if state.recovery.is_some() &&
                number > state.start_height() &&
                crate::rules::decode_extra_data_prefix(&header.extra_data)
                    .map_or(true, |extra| extra.generation != state.generation)
            {
                return Err(AbciError::SafetyHalt(
                    "old-generation header beyond recovery start".into(),
                ));
            }
            expected = header.parent_hash;
        }
        Ok(())
    }

    /// The Comet block ID committed at `height`; pruned or never-held history retries.
    fn committed_comet_hash(&self, state: &AppState, height: u64) -> Result<B256, AbciError> {
        if height == state.last_height {
            return Ok(state.last_comet_hash);
        }
        self.store
            .load_comet_hash(height)?
            .ok_or_else(|| AbciError::Trust(format!("missing committed Comet hash at {height}")))
    }

    /// Checks a decided block at the pending target height against the target's hashes.
    pub(super) fn check_trust_candidate(
        &self,
        height: u64,
        hash: B256,
        comet_hash: B256,
    ) -> Result<(), AbciError> {
        let Some(target) = self.trust.target.as_ref().filter(|t| t.height == height) else {
            return Ok(());
        };
        if hash == target.hash && target.comet_hash.is_none_or(|comet| comet == comet_hash) {
            return Ok(());
        }
        Err(AbciError::SafetyHalt(format!("decided checkpoint hash mismatch at {height}")))
    }
}
