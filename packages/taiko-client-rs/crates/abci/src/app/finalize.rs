//! `FinalizeBlock` and `Commit`.
//!
//! `FinalizeBlock` is deterministic: every L1 fact a block consumes travels in the block, so a
//! replaying or block-syncing node derives what a voting node derived. Reads of L2 state happen
//! at fixed block hashes, never at the moving EL head. A decided block that fails a check is a
//! safety halt.

use crate::wire::{request, response};
use std::{collections::BTreeMap, fmt, future::Future, time::Duration};

use alloy_primitives::{B256, Bytes, U256};
use etna_core::staking::StakingWords;
use tendermint::{
    abci::{Code, types::ExecTxResult},
    block::Height,
    vote::Power,
};

use tokio::time::Instant;

use super::{
    AbciError, App, FINALIZE_RETRY_ESCALATE, FINALIZE_RETRY_INITIAL, FINALIZE_RETRY_MAX, app_hash,
    deadline,
    last_commit::committed_flags,
    unix_secs,
    validate::{Rejection, Validated, select_block_rules, validate_selected_block},
};
use crate::{
    committee::{self, SignerSet, SignerSource},
    engine::{Engine, EngineError, PayloadVerdict, staking::staking_words},
    envelope::{EtnaEnvelope, single_envelope},
    fallback::{FallbackKeys, fetch_fallback_keys},
    l1::{L1Source, OwnFinality, RawL1Header, ReadBounded, own_finality},
    metrics::AbciMetrics,
    store::{AppState, SEGMENT_HEIGHTS, SignerStatus, Signers},
    types::{AnchorState, ParentInfo},
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Authenticates a decided envelope and settles its payload.
    ///
    /// A cached `ProcessProposal` verdict is reused; without one the block is validated cold.
    /// Only after execution do its post-state and anchor decide the set signing `height + 2`.
    /// State stays pending until `Commit`. Invalid decisions halt; EL and L1 failures retry.
    ///
    /// An imported store reconciles first, so no block executes over an unchecked floor.
    pub(super) async fn finalize_block(
        &mut self,
        req: request::FinalizeBlock,
    ) -> Result<response::FinalizeBlock, AbciError> {
        let _timer = AbciMetrics::finalize_seconds().start_timer();
        let height = req.height.value();
        if self.state.as_ref().is_some_and(|state| state.execution_floor.is_some()) {
            self.reconcile_el_once("FinalizeBlock reconciliation").await?;
        }
        let Some(state) = &self.state else {
            return Err(AbciError::Uninitialized("FinalizeBlock"));
        };
        // At h the decided header commits the set signing h+1, before this response's
        // updates take effect at h+2. Its hash checks keys/powers, not proposer priorities.
        let next_validators_hash = state
            .val_state
            .next
            .validators_hash()
            .map_err(|error| safety_halt(height, "next_validators_hash", error))?;
        if req.next_validators_hash.as_bytes() != next_validators_hash.as_slice() {
            return Err(AbciError::SafetyHalt(format!(
                "height {height}: next_validators_hash contradicts the validator-state replica"
            )));
        }
        let (validated, cold) = match self.verdicts.remove(&req.hash) {
            Some(verdict) => (verdict, false),
            None => (self.validate_cold(state, &req, height).await?, true),
        };
        let mut next = next_state(state, &validated, height);
        next.last_comet_hash = match req.hash {
            tendermint::Hash::Sha256(hash) => B256::from(hash),
            tendermint::Hash::None => {
                return Err(AbciError::SafetyHalt("decided Comet hash is absent".into()))
            }
        };

        let hash = next.parent.hash;
        self.check_trust_candidate(height, hash, next.last_comet_hash)?;
        let finalized = next.anchor.inbox.last_checkpoint_hash;
        self.settle(height, &validated, finalized).await?;
        self.store.save_execution_block(&validated.block)?;

        // CometBFT applies these updates at height + 2, so they are the diff from the replica's
        // next set. A change set CometBFT would refuse must halt the replica first.
        let (signers, decided, anchored) = self.decide_signers(&next, height).await?;
        next.fallback_keys = kept_fallback_keys(&next, anchored);
        let updates =
            committee::validator_updates(&state.val_state.next.members(), &signers.members);
        next.parent_signers = state.val_state.current.entries.clone();
        next.val_state = state
            .val_state
            .advance(&updates)
            .map_err(|error| safety_halt(height, "validator_state", error))?;
        next.signers = Signers { next: state.signers.after, after: decided };
        let validator_updates = updates
            .iter()
            .map(|&update| validator_update(height, update))
            .collect::<Result<Vec<_>, _>>()?;

        tracing::debug!(
            height,
            %hash,
            anchor = next.anchor.number,
            forced = ?validated.forced,
            cold,
            source = ?signers.source,
            validator_updates = validator_updates.len(),
            "block finalized"
        );
        // CONS-3.1-8: the validator state includes this response's updates.
        let app_hash = app_hash(&next);
        self.pending = Some(next);
        self.pending_val_updates = updates;
        Ok(response::FinalizeBlock {
            events: vec![],
            tx_results: vec![ExecTxResult { code: Code::Ok, ..Default::default() }],
            validator_updates,
            consensus_param_updates: None,
            app_hash,
        })
    }

    /// Validates a decided block this node did not judge live (SYNC-9-1), including the
    /// node-local anchor, checkpoint and forced checks. A failed check is a safety halt.
    ///
    /// Transactions that are not exactly one envelope wait while their anchor header is not yet
    /// final or supported (RECOV-8-6).
    async fn validate_cold(
        &self,
        state: &AppState,
        req: &request::FinalizeBlock,
        height: u64,
    ) -> Result<Validated, AbciError> {
        let committed = committed_flags(&state.parent_signers, &req.decided_last_commit.votes)
            .map_err(|error| safety_halt(height, "last_commit", Rejection::LastCommit(error)))?;
        let bft_secs = unix_secs(req.time);
        let txs: Vec<Bytes> = req.txs.iter().cloned().map(Bytes::from).collect();
        let env = match single_envelope(&txs) {
            Ok(env) => env,
            Err(error) => {
                loop {
                    match self.check_header_format(&txs).await {
                        Ok(()) => break,
                        Err(reason) if reason.requires_dependency_repair() => {
                            return Err(AbciError::SafetyHalt(reason.to_string()));
                        }
                        Err(reason) => {
                            tracing::warn!(height, %reason, "waiting for L1 finality or header support");
                            tokio::time::sleep(FINALIZE_RETRY_MAX).await;
                        }
                    }
                }
                return Err(invalid_block(height, &Rejection::from(error)));
            }
        };
        let chain = state.chain_context();
        // Select the ruleset before the seat-word read, so an unknown ruleset waits for an
        // upgrade instead of failing on a read only ruleset 0 needs.
        let anchor = loop {
            match select_block_rules(&chain, &self.params, &env, height, bft_secs) {
                Ok(anchor) => break anchor,
                Err(Rejection::Rule(crate::rules::RuleViolation::UnsupportedRuleset { rules })) => {
                    self.confirm_unsupported_rules(state, height, bft_secs, &env).await?;
                    tracing::warn!(height, rules, "waiting for ruleset support; upgrade the node");
                    tokio::time::sleep(FINALIZE_RETRY_MAX).await;
                }
                Err(error) => return Err(invalid_block(height, &error)),
            }
        };
        let miss_bitmap = self.decided_miss_bitmap(state, height, &committed).await?;
        let mut validated = validate_selected_block(
            &chain,
            &self.params,
            &env,
            height,
            bft_secs,
            req.proposer_address,
            miss_bitmap,
            anchor,
        )
        .map_err(|error| invalid_block(height, &error))?;
        if let Some(witness) = &env.anchor {
            self.confirm_anchor(height, &witness.l1_header).await?;
            self.confirm_checkpoint(state, height, &validated.anchor).await?;
        }
        validated.forced = self.confirm_forced(state, height, &validated).await?;
        Ok(validated)
    }

    /// The decided block's `missBitmap`, read at the committed parent's hash so a replay reads
    /// the same words. Retryable failures wait; any other failure is a safety halt.
    async fn decided_miss_bitmap(
        &self,
        state: &AppState,
        height: u64,
        committed: &[bool],
    ) -> Result<u128, AbciError> {
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        loop {
            match self.miss_bitmap(state, committed).await {
                Ok(bitmap) => return Ok(bitmap),
                Err(wait) if wait.retryable_dependency() && !wait.requires_dependency_repair() => {
                    backoff.wait(SEAT_WORD_READ, &wait.to_string()).await;
                }
                Err(error) => {
                    return Err(safety_halt(
                        height,
                        error.label(),
                        format!("the parent's key-to-seat words cannot be read: {error}"),
                    ));
                }
            }
        }
    }

    /// The set that signs `height + 2`, its status record, and the anchor-proven fallback key
    /// list when held or fetched.
    ///
    /// The candidate snapshot is read from the block's post-state; when unusable, the fallback
    /// keys sign at power 1, taken from state, a prefetch, or the own L1.
    async fn decide_signers(
        &self,
        next: &AppState,
        height: u64,
    ) -> Result<(SignerSet, SignerStatus, Option<FallbackKeys>), AbciError> {
        let facts = &next.anchor.inbox;
        let (hash, min_total_stake) = (facts.fallback_keys_hash, facts.min_total_stake);
        let held =
            next.fallback_keys.get(&hash).cloned().or_else(|| self.prefetched_fallback_keys(hash));
        // COMM-4.3-3a: a minimum of 2^256 − 1 rules every candidate out, so skip the read.
        let unusable = if min_total_stake == U256::MAX {
            None
        } else {
            let words =
                self.decided_staking_words(next.parent.hash, height, min_total_stake).await?;
            match committee::candidate_members(height, &words, min_total_stake) {
                Ok(members) => {
                    let decided = SignerStatus::candidate(
                        height,
                        words.total_stake,
                        min_total_stake,
                        members.len(),
                    );
                    let set = SignerSet { source: SignerSource::Candidate, members };
                    return Ok((set, decided, held));
                }
                Err(cause) => Some((cause, words.total_stake)),
            }
        };
        let keys = match held {
            Some(keys) => keys,
            None => self.decided_fallback_keys(height, &next.anchor).await,
        };
        let decided = match unusable {
            Some((cause, total_stake)) => {
                SignerStatus::fallback(&keys, cause, total_stake, min_total_stake)
            }
            None => SignerStatus::min_total_stake_max(&keys),
        };
        Ok((
            SignerSet { source: SignerSource::Fallback, members: keys.validator_set() },
            decided,
            Some(keys),
        ))
    }

    /// The candidate snapshot in the post-state of block `hash`, read at that hash. Retryable
    /// failures wait; any other engine error is a safety halt.
    async fn decided_staking_words(
        &self,
        hash: B256,
        height: u64,
        min_total_stake: U256,
    ) -> Result<StakingWords, AbciError> {
        let limit = self.opts.engine_timeout;
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        loop {
            let read =
                staking_words(self.engine(), self.params.staking, hash, height, min_total_stake);
            let reason = match tokio::time::timeout(limit, read).await {
                Ok(Ok(words)) => return Ok(words),
                Ok(Err(error)) if error.is_retryable() => error.to_string(),
                Ok(Err(error)) => {
                    return Err(safety_halt(
                        height,
                        "staking_words",
                        format!("the staking snapshot of block {hash} cannot be read: {error}"),
                    ));
                }
                Err(_) => format!("timed out after {limit:?}"),
            };
            backoff.wait(STAKING_WORD_READ, &reason).await;
        }
    }

    /// The fallback key list `anchor` proves, from the own L1. Failures are node-local: the
    /// block waits, never halts and never takes another set.
    async fn decided_fallback_keys(&self, height: u64, anchor: &AnchorState) -> FallbackKeys {
        let hash = anchor.inbox.fallback_keys_hash;
        let l1 = ReadBounded { l1: self.l1.clone(), limit: self.opts.list_read_timeout() };
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        loop {
            match fetch_fallback_keys(&l1, self.params.inbox, hash, anchor.hash, anchor.number, 0)
                .await
            {
                Ok(keys) => return keys,
                Err(error) => {
                    let reason = format!("fallback key list {hash}: {error}");
                    backoff.wait(FALLBACK_KEYS_FETCH, &reason).await;
                }
            }
        }
    }

    /// Authenticates the fixed-core facts before waiting for software support, so a forged
    /// header claiming a newer ruleset still halts.
    async fn confirm_unsupported_rules(
        &self,
        state: &AppState,
        height: u64,
        bft_secs: u64,
        env: &EtnaEnvelope,
    ) -> Result<(), AbciError> {
        let anchor = if let Some(witness) = &env.anchor {
            self.confirm_anchor(height, &witness.l1_header).await?;
            let anchor = crate::l1::verify_anchor_witness(witness, self.params.inbox)
                .map_err(|e| invalid_block(height, &Rejection::Witness(e)))?;
            self.confirm_checkpoint(state, height, &anchor).await?;
            anchor
        } else {
            state.anchor.clone()
        };
        let timestamp =
            crate::rules::block_timestamp(state.parent.timestamp, bft_secs, anchor.timestamp);
        if env.block.header.timestamp != timestamp {
            return Err(invalid_block(
                height,
                &Rejection::Rule(crate::rules::RuleViolation::header_field(
                    "timestamp",
                    &timestamp,
                    &env.block.header.timestamp,
                )),
            ));
        }
        crate::rules::check_anchor_freshness(
            timestamp,
            anchor.timestamp,
            state.timing.max_anchor_age,
        )
        .map_err(|e| invalid_block(height, &Rejection::Rule(e)))
    }

    /// Handles `Commit`: persists the pending state and makes it the committed state.
    ///
    /// Owned execution repair is retired first, so its failure blocks the write. Per-height
    /// records are saved before the state; records below a raised
    /// [`AppState::comet_history_floor`] are pruned after it is durable (a failed prune only
    /// logs and is retried at the next raise). Answers `retain_height = 0`.
    pub(super) fn commit(&mut self) -> Result<response::Commit, AbciError> {
        self.clear_execution_repair().map_err(|error| {
            if !matches!(error, AbciError::SafetyHalt(_) | AbciError::Store(_)) &&
                super::classify(&error) == super::ErrorClass::Contradiction
            {
                super::contradiction_halt(error)
            } else {
                error
            }
        })?;
        let pending = self.pending.as_ref().ok_or(AbciError::NothingToCommit)?;
        self.store.save_comet_hash(pending.last_height, pending.last_comet_hash)?;
        if pending.last_height % SEGMENT_HEIGHTS == 0 {
            self.store.save_val_state(&pending.val_state)?;
        }
        self.store.save_val_updates(pending.last_height, &self.pending_val_updates)?;
        self.store.save(pending)?;
        let floor = pending.comet_history_floor();
        if self.state.as_ref().is_none_or(|state| state.comet_history_floor() < floor) {
            if let Err(error) = self.store.prune_comet_hashes(floor) {
                tracing::warn!(%error, floor, "could not prune committed Comet history");
            }
            if let Err(error) = self.store.prune_val_records(floor) {
                tracing::warn!(%error, floor, "could not prune committed validator records");
            }
            if let Err(error) = self.store.prune_execution_blocks(floor) {
                tracing::warn!(%error, floor, "could not prune committed execution blocks");
            }
        }
        let report = super::AppHashReport::of(pending);
        tracing::info!(
            height = report.height,
            hash = %report.el_hash,
            app_hash = %report.app_hash,
            val_state_hash = %report.val_state_hash,
            "block committed"
        );
        self.state = self.pending.take();
        self.pending_val_updates.clear();
        self.verdicts.clear();
        let state = self.state.as_ref().expect("just committed");
        self.prepare_next_height(state);
        self.clear_halt();
        self.publish_state_metrics();
        let state = self.state.as_ref().expect("committed state");
        self.trust.committed(state);
        // SYNC-9-6a: a checkpoint above the last matched one stays pending until compared.
        self.observe_anchor_checkpoint(&state.anchor);
        Ok(response::Commit { data: Default::default(), retain_height: Height::from(0u32) })
    }

    /// Makes the EL execute the decided block (unless already executed) and adopt it as head.
    /// Retries until it does: `FinalizeBlock` must not answer before the EL holds the block.
    ///
    /// FCU `SYNCING` means the EL lost the block, so the payload is re-sent. Payload `SYNCING`
    /// means it lacks ancestry, which it only backfills once an FCU names a head, so the block is
    /// sent as head before the payload is retried. `INVALID` and non-retryable errors halt.
    async fn settle(&self, height: u64, v: &Validated, finalized: B256) -> Result<(), AbciError> {
        let hash = v.block.header.hash_slow();
        let mut executed = v.executed;
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        loop {
            let (method, reason) = if executed {
                let method = FCU;
                match self
                    .el_call(
                        height,
                        method,
                        self.engine.forkchoice(hash, self.trusted_safe(hash), finalized),
                    )
                    .await?
                {
                    Settled::Valid => return Ok(()),
                    Settled::Syncing => {
                        executed = false;
                        (method, "the execution engine lacks the block; re-sending it".to_string())
                    }
                    Settled::Retry(reason) => (method, reason),
                }
            } else {
                let method = "engine_newPayload";
                match self.el_call(height, method, self.engine.new_payload(&v.block)).await? {
                    Settled::Valid => {
                        executed = true;
                        continue;
                    }
                    Settled::Syncing => {
                        // The EL may have lost the committed suffix since ACCEPT: re-feed it
                        // from the execution archive when the store has one.
                        if let Some(state) = &self.state &&
                            matches!(
                                self.store.load_execution_block(state.last_height)?,
                                crate::store::Record::Valid(_)
                            )
                        {
                            self.nudge_committed_head(height, state).await?;
                        }
                        let nudge =
                            self.engine.forkchoice(hash, self.trusted_safe(hash), finalized);
                        let reason = match self.el_call(height, FCU, nudge).await? {
                            Settled::Valid => return Ok(()),
                            Settled::Syncing => {
                                "the execution engine is syncing; pointed it at the block".into()
                            }
                            Settled::Retry(error) => format!(
                                "the execution engine is syncing; pointing it at the block failed: \
                                 {error}"
                            ),
                        };
                        (method, reason)
                    }
                    Settled::Retry(reason) => (method, reason),
                }
            };
            backoff.wait(method, &reason).await;
        }
    }

    /// The FCU safe hash: `hash` only in a ready trust session, else zero (unknown).
    fn trusted_safe(&self, hash: B256) -> B256 {
        if self.trust.snapshot().is_ready() { hash } else { B256::ZERO }
    }

    /// Confirms that an unjudged block's anchor `header` is final and canonical in the own L1.
    ///
    /// Not-yet-final waits. A safety halt needs off-chain reads spanning
    /// [`ANCHOR_OFF_CHAIN_WINDOW`], so a briefly stale L1 backend can recover.
    pub(super) async fn confirm_anchor(
        &self,
        height: u64,
        header: &RawL1Header,
    ) -> Result<(), AbciError> {
        let (number, hash) = (header.number(), header.hash());
        let off_chain = |detail: String| {
            invalid_block(height, &Rejection::AnchorOffChain { number, hash, detail })
        };
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        let mut suspect_since = None;
        loop {
            let reason = match self.read_anchor(header).await {
                AnchorRead::Confirmed => return Ok(()),
                AnchorRead::Integrity(reason) => return Err(AbciError::SafetyHalt(reason)),
                AnchorRead::OffChain(detail) => {
                    let since = suspect_since.get_or_insert_with(Instant::now);
                    if since.elapsed() >= ANCHOR_OFF_CHAIN_WINDOW {
                        return Err(off_chain(detail));
                    }
                    format!("re-reading before a safety halt: {detail}")
                }
                AnchorRead::Pending(reason) => {
                    suspect_since = None;
                    reason
                }
            };
            backoff.wait("L1 anchor confirmation", &reason).await;
        }
    }

    /// Confirms that an unjudged block's anchor `lastCheckpoint` names a local block; a conflict
    /// is a safety halt.
    ///
    /// An EL missing the block only backfills once an FCU names a head, which `settle` sends only
    /// after this check, so each wait first points the EL at the committed parent.
    async fn confirm_checkpoint(
        &self,
        state: &AppState,
        height: u64,
        anchor: &crate::types::AnchorState,
    ) -> Result<(), AbciError> {
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        loop {
            let reason = match self.check_anchor_checkpoint(state, anchor).await {
                Ok(()) => return Ok(()),
                Err(conflict) if conflict.is_checkpoint_conflict() => {
                    return Err(invalid_block(height, &conflict));
                }
                Err(missing @ Rejection::LocalBlockMissing(_)) => {
                    let nudge = self.nudge_committed_head(height, state).await?;
                    format!("{missing}; {nudge}")
                }
                Err(wait) if wait.retryable_dependency() && !wait.requires_dependency_repair() => {
                    wait.to_string()
                }
                Err(error) => {
                    return Err(safety_halt(
                        height,
                        error.label(),
                        format!("checkpoint ancestry check failed: {error}"),
                    ));
                }
            };
            backoff.wait("checkpoint ancestry", &reason).await;
        }
    }

    /// Restores committed execution and points the EL at the committed parent, describing the
    /// answer. `INVALID` and non-retryable errors halt.
    pub(super) async fn nudge_committed_head(
        &self,
        height: u64,
        state: &AppState,
    ) -> Result<String, AbciError> {
        match self.restore_committed_execution(state).await {
            Ok(_) => {}
            Err(error) if super::classify(&error) == super::ErrorClass::MissingData => {
                tracing::warn!(height, %error, "committed execution recovery waiting for EL");
            }
            Err(error) if super::classify(&error) == super::ErrorClass::Contradiction => {
                return Err(super::contradiction_halt(error));
            }
            Err(error) => return Err(error),
        }
        self.point_committed_head(height, state).await
    }

    /// Sends only the committed-head FCU, with unknown safe and finalized. Prepare waiters call
    /// it themselves so no background task can race a later decided head.
    pub(super) async fn point_committed_head(
        &self,
        height: u64,
        state: &AppState,
    ) -> Result<String, AbciError> {
        let nudge = self.engine.forkchoice(state.parent.hash, B256::ZERO, B256::ZERO);
        Ok(match self.el_call(height, FCU, nudge).await? {
            Settled::Valid => "pointed the execution engine at the committed head".into(),
            Settled::Syncing => {
                "the execution engine is syncing to the committed head it was pointed at".into()
            }
            Settled::Retry(error) => {
                format!("pointing the execution engine at the committed head failed: {error}")
            }
        })
    }

    /// One read of the own L1 about the anchor `header`. Above the own finalized block, L1
    /// timestamps rise by at least a second per block, so an older header is off the chain.
    async fn read_anchor(&self, header: &RawL1Header) -> AnchorRead {
        let (number, limit) = (header.number(), self.opts.l1_timeout);
        let finality = own_finality(self.l1(), number, header.hash());
        let finalized = match deadline("L1 finality", limit, finality).await {
            Ok(OwnFinality::NotFinal { finalized }) => finalized,
            Ok(OwnFinality::Canonical) => return AnchorRead::Confirmed,
            Ok(OwnFinality::OffChain { own }) => {
                return AnchorRead::OffChain(format!("the own L1 holds {own} at that number"));
            }
            Err(rejection) => return AnchorRead::failed(rejection),
        };
        let own = match deadline("L1 header", limit, self.l1.header(finalized)).await {
            Ok(own) => own,
            Err(rejection) => return AnchorRead::failed(rejection),
        };
        let earliest = own.timestamp().saturating_add(number - finalized);
        if header.timestamp() < earliest {
            return AnchorRead::OffChain(format!(
                "its timestamp {} is below {earliest}, the earliest a block {number} can have \
                 after the own finalized block {finalized}",
                header.timestamp()
            ));
        }
        AnchorRead::Pending(format!("own L1 finalized {finalized}, below the anchor {number}"))
    }

    /// Completes a cold forced decision; a canonical skip builds the singleton on the parent's
    /// historical state. A non-retryable engine error halts (RECOV-8-13), as does a build that
    /// contradicts the skip. Never canonicalize the singleton result; keep the pinned EL's
    /// `allow-unwind-canonical-header` disabled for historical probes.
    async fn confirm_forced(
        &self,
        state: &AppState,
        height: u64,
        v: &Validated,
    ) -> Result<Option<u64>, AbciError> {
        use crate::engine::forced::{ForcedBuildContext, ForcedBuildError, verify_forced};
        let limit = self.opts.engine_timeout;
        let mut backoff = Backoff::new(DECIDED_BLOCK, height);
        loop {
            let build = verify_forced(
                self.engine(),
                ForcedBuildContext { expected: &v.expected, anchor_hash: v.anchor.hash },
                &v.decision,
            );
            let reason = match tokio::time::timeout(limit, build).await {
                Ok(Ok(consumed)) => return Ok(consumed),
                Ok(Err(ForcedBuildError::Engine(e))) if e.is_retryable_build() => e.to_string(),
                Ok(Err(ForcedBuildError::Engine(e))) => {
                    return Err(safety_halt(
                        height,
                        FORCED_SKIP_PROBE,
                        format!(
                            "{}: {e}; restore historical parent state before replay",
                            cannot_build_on(&state.parent)
                        ),
                    ))
                }
                Ok(Err(e)) => return Err(invalid_block(height, &Rejection::ForcedBuild(e))),
                Err(_) => format!("timed out after {limit:?}"),
            };
            let ready = self.execution_parent_ready(state).await?;
            let diagnostic = format!(
                "{}: {reason}; committed execution parent available: {ready}",
                cannot_build_on(&state.parent)
            );
            backoff.wait(FORCED_SKIP_PROBE, &diagnostic).await;
        }
    }

    /// Runs the EL call `call` within the engine deadline and sorts its answer.
    async fn el_call(
        &self,
        height: u64,
        method: &'static str,
        call: impl Future<Output = Result<PayloadVerdict, EngineError>>,
    ) -> Result<Settled, AbciError> {
        let limit = self.opts.engine_timeout;
        match tokio::time::timeout(limit, call).await {
            Ok(Ok(PayloadVerdict::Valid)) => Ok(Settled::Valid),
            Ok(Ok(PayloadVerdict::Syncing)) => Ok(Settled::Syncing),
            Ok(Ok(PayloadVerdict::Invalid(reason))) => Err(safety_halt(
                height,
                "payload_invalid",
                format!("{method} answered INVALID: {reason}"),
            )),
            Ok(Err(e)) if e.is_retryable() => Ok(Settled::Retry(e.to_string())),
            Ok(Err(e)) => Err(safety_halt(height, "engine_error", format!("{method} failed: {e}"))),
            Err(_) => Ok(Settled::Retry(format!("timed out after {limit:?}"))),
        }
    }
}

/// The Engine API method name of a forkchoice update.
const FCU: &str = "engine_forkchoiceUpdated";

/// What `FinalizeBlock`'s [`Backoff`] retries, for its logs.
pub(super) const DECIDED_BLOCK: &str = "the decided block";

/// What [`App::decided_miss_bitmap`] retries, for its logs.
const SEAT_WORD_READ: &str = "seat word read";

/// What [`App::decided_staking_words`] retries, for its logs.
const STAKING_WORD_READ: &str = "staking word read";

/// What [`App::decided_fallback_keys`] retries, for its logs.
const FALLBACK_KEYS_FETCH: &str = "fallback key list fetch";

/// Minimum continuous suspicion interval before repeated L1 disagreements justify a halt.
const ANCHOR_OFF_CHAIN_WINDOW: Duration = Duration::from_secs(5);

/// Diagnostic label for cold canonical-skip probes (retry `method` and halt `reason`).
const FORCED_SKIP_PROBE: &str = "forced_skip_probe";

/// Why the EL may not probe a forced transaction on `parent`.
fn cannot_build_on(parent: &ParentInfo) -> String {
    format!(
        "the EL cannot build on parent {} ({}); it may lack that block, or its historical state if \
         it prunes state history or was restored from a later snapshot",
        parent.number, parent.hash
    )
}

/// What one EL call of `FinalizeBlock` came to, short of a safety halt.
#[derive(Debug)]
enum Settled {
    /// `VALID`.
    Valid,
    /// `SYNCING`/`ACCEPTED`: the EL cannot execute (or does not hold) the block yet.
    Syncing,
    /// A retryable engine error or an elapsed deadline, rendered.
    Retry(String),
}

/// What one read of the own L1 says about a decided block's anchor header.
#[derive(Debug)]
enum AnchorRead {
    /// The own L1 finalized this very header.
    Confirmed,
    /// The header cannot be on the own L1 chain, for the given reason.
    OffChain(String),
    /// The own L1 is unreachable or has not finalized the header yet, for the given reason.
    Pending(String),
    /// The own L1 supplied malformed or contradictory data requiring operator repair.
    Integrity(String),
}

impl AnchorRead {
    /// Classifies own-node errors without treating malformed replies as temporary lag.
    fn failed(error: Rejection) -> Self {
        if error.requires_dependency_repair() {
            Self::Integrity(error.to_string())
        } else {
            Self::Pending(error.to_string())
        }
    }
}

/// The doubling pause schedule of one request's retries on missing data (SYNC-9-7).
#[derive(Debug)]
pub(super) struct Backoff {
    /// What is retried, for the logs, e.g. "the decided block".
    what: &'static str,
    /// The height the retried request is about, for the logs.
    height: u64,
    /// When the retries started.
    since: Instant,
    /// The next pause.
    pause: Duration,
    /// Whether retries escalate to ERROR after [`FINALIZE_RETRY_ESCALATE`].
    escalates: bool,
}

impl Backoff {
    /// `FinalizeBlock`'s schedule, which escalates to ERROR.
    pub(super) fn new(what: &'static str, height: u64) -> Self {
        Self { what, height, since: Instant::now(), pause: FINALIZE_RETRY_INITIAL, escalates: true }
    }

    /// A startup schedule, which stays at WARN: normal startup waits last far longer.
    pub(super) fn startup(what: &'static str, height: u64) -> Self {
        Self { escalates: false, ..Self::new(what, height) }
    }

    /// Whether retries have reached [`FINALIZE_RETRY_ESCALATE`] on an escalating schedule.
    pub(super) fn escalated(&self) -> bool {
        self.escalates && self.since.elapsed() >= FINALIZE_RETRY_ESCALATE
    }

    /// Logs the retry of `method` and sleeps the current pause, doubling the next.
    pub(super) async fn wait(&mut self, method: &'static str, reason: &str) {
        let (what, height) = (self.what, self.height);
        let (retry_in, retrying_for) = (self.pause, self.since.elapsed());
        if self.escalated() {
            tracing::error!(
                height,
                method,
                %reason,
                ?retrying_for,
                ?retry_in,
                "{what} still does not settle; retrying"
            );
        } else {
            tracing::warn!(height, method, %reason, ?retry_in, "retrying {what}");
        }
        tokio::time::sleep(self.pause).await;
        self.pause = self.pause.saturating_mul(2).min(FINALIZE_RETRY_MAX);
    }
}

/// The state after committing `v` at `height`, before the signer decision.
fn next_state(state: &AppState, v: &Validated, height: u64) -> AppState {
    let header = &v.block.header;
    let mut next = state.clone();
    next.last_height = height;
    next.parent = ParentInfo {
        number: header.number,
        hash: header.hash_slow(),
        timestamp: header.timestamp,
        gas_limit: header.gas_limit,
        gas_used: header.gas_used,
        base_fee: header
            .base_fee_per_gas
            .expect("a validated header carries the derived base fee (rules::check_header)"),
        difficulty: header.difficulty,
        grandparent_timestamp: state.parent.timestamp,
    };
    next.anchor = v.anchor.clone();
    if v.forced.is_some() {
        // The cursor is below the anchor's `uint48` tail, so this cannot overflow.
        next.forced_cursor = state.forced_cursor + 1;
    }
    next
}

/// The fallback key lists `next` keeps: the anchor-proven list and the recovery origin's, which
/// a restart requires. Node-local caches, outside the app hash.
fn kept_fallback_keys(
    next: &AppState,
    anchored: Option<FallbackKeys>,
) -> BTreeMap<B256, FallbackKeys> {
    let origin = next.recovery.as_ref().map(|origin| origin.fallback_keys_hash);
    let mut kept: BTreeMap<_, _> = next
        .fallback_keys
        .iter()
        .filter(|&(hash, _)| Some(*hash) == origin)
        .map(|(hash, keys)| (*hash, keys.clone()))
        .collect();
    if let Some(keys) = anchored {
        kept.insert(keys.hash(), keys);
    }
    kept
}

/// The CometBFT validator update setting `pubkey`'s power (0 removes it); a power outside
/// `int64` is a corrupt state and halts.
fn validator_update(
    height: u64,
    (pubkey, power): (crate::key::ConsensusKey, u64),
) -> Result<crate::wire::ValidatorUpdate, AbciError> {
    let pub_key = pubkey;
    let power = Power::try_from(power).map_err(|e| {
        safety_halt(height, "validator_power", format!("validator {pubkey} power {power}: {e}"))
    })?;
    Ok(crate::wire::ValidatorUpdate { pub_key, power })
}

/// The safety halt of the decided block at `height` that fails `rejection`.
fn invalid_block(height: u64, rejection: &Rejection) -> AbciError {
    safety_halt(height, rejection.label(), format!("invalid block: {rejection}"))
}

/// Logs a safety halt of the decided block at `height` and returns it.
fn safety_halt(height: u64, reason: &'static str, detail: impl fmt::Display) -> AbciError {
    tracing::error!(height, reason, error = %detail, "safety halt in FinalizeBlock");
    AbciError::SafetyHalt(format!("decided block {height}: {detail}"))
}
