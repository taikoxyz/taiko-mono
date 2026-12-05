//! `ProcessProposal`: the deterministic checks, then the node-local ¹ checks (anchor finality,
//! checkpoint ancestry, forced skip probe, EL execution).

use crate::wire::{request, response};
use alloy_primitives::Bytes;

use super::{
    AbciError, App, deadline,
    last_commit::committed_flags,
    unix_secs,
    validate::{Rejection, Validated, select_block_rules, validate_selected_block},
};
use crate::{
    engine::{Engine, PayloadVerdict},
    envelope::{AnchorWitness, single_envelope},
    l1::{L1Source, OwnFinality, own_finality},
    metrics::AbciMetrics,
    rules::RuleViolation,
    store::AppState,
    types::AnchorState,
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `ProcessProposal`: `ACCEPT` iff the proposal is valid in this node's view.
    ///
    /// An accepted verdict is cached by block hash for `FinalizeBlock`. Temporary dependencies
    /// wait rather than reject falsely; only own-node integrity failures are errors.
    pub(super) async fn process_proposal(
        &mut self,
        req: request::ProcessProposal,
    ) -> Result<response::ProcessProposal, AbciError> {
        let _timer = AbciMetrics::process_seconds().start_timer();
        let height = req.height.value();
        let verdict = match &self.state {
            None => return Err(AbciError::Uninitialized("ProcessProposal")),
            Some(state) => {
                let mut backoff = super::finalize::Backoff::new("proposal dependency", height);
                loop {
                    let result = self.judge(state, &req).await;
                    if result.as_ref().err().is_some_and(Rejection::retryable_dependency) {
                        let rejection = result.as_ref().expect_err("retryable rejection");
                        let reason = if matches!(
                            rejection,
                            Rejection::PayloadSyncing | Rejection::LocalBlockMissing(_)
                        ) {
                            let nudge = self.nudge_committed_head(height, state).await?;
                            format!("{rejection}; {nudge}")
                        } else if matches!(
                            rejection,
                            Rejection::Timeout(_) |
                                Rejection::Engine(_) |
                                Rejection::ElState(_) |
                                Rejection::ForcedBuild(
                                    crate::engine::forced::ForcedBuildError::Engine(_)
                                )
                        ) {
                            let ready = self.execution_parent_ready(state).await?;
                            format!("{rejection}; committed execution parent available: {ready}")
                        } else {
                            rejection.to_string()
                        };
                        backoff.wait("ProcessProposal dependency", &reason).await;
                        continue;
                    }
                    break result;
                }
            }
        };
        match verdict {
            Ok(validated) => {
                tracing::debug!(height, hash = %req.hash, "proposal accepted");
                AbciMetrics::process_accepted().inc();
                self.clear_halt();
                self.verdicts.insert(req.hash, validated);
                Ok(response::ProcessProposal::Accept)
            }
            Err(rejection) => {
                if rejection.requires_dependency_repair() {
                    return Err(AbciError::SafetyHalt(rejection.to_string()));
                }
                AbciMetrics::process_rejected().with_label_values(&[rejection.label()]).inc();
                self.note_rejection("ProcessProposal", height, &rejection);
                Ok(response::ProcessProposal::Reject)
            }
        }
    }

    /// Judges one proposal on top of `state`.
    ///
    /// Supersession is reported only after the anchor is confirmed final, since a forged header
    /// could claim a later generation. Anchor age is measured against the derived block
    /// timestamp, never the moving local finalized head.
    async fn judge(
        &self,
        state: &AppState,
        req: &request::ProcessProposal,
    ) -> Result<Validated, Rejection> {
        let votes = req.proposed_last_commit.as_ref().map_or(&[][..], |commit| &commit.votes);
        let committed = committed_flags(&state.parent_signers, votes)?;
        if self.superseded {
            return Err(Rejection::ChainSuperseded);
        }
        if req.txs.is_empty() {
            return Err(Rejection::PlaceholderProposal);
        }
        let txs: Vec<Bytes> = req.txs.iter().cloned().map(Bytes::from).collect();
        let env = match single_envelope(&txs) {
            Ok(env) => env,
            Err(error) => {
                // Every outcome rejects (RECOV-8-6); the own L1 only names the reason, so a
                // temporary answer about a number the proposer chose never keeps this pending.
                return Err(match self.check_header_format(&txs).await {
                    Err(reason) if !reason.retryable_dependency() => reason,
                    _ => error.into(),
                });
            }
        };
        let (height, bft_secs) = (req.height.value(), unix_secs(req.time));
        let chain = state.chain_context();
        // Select the ruleset before the seat-word read, so an unknown ruleset is refused at once.
        let anchor = match select_block_rules(&chain, &self.params, &env, height, bft_secs) {
            Err(l1_fact @ Rejection::Superseded { .. }) => {
                // Without a witness the facts are the committed parent's, already trusted.
                if let Some(w) = &env.anchor {
                    self.check_anchor_final(w).await?;
                }
                return Err(l1_fact);
            }
            other => other?,
        };
        let miss_bitmap = self.miss_bitmap(state, &committed).await?;
        let mut validated = validate_selected_block(
            &chain,
            &self.params,
            &env,
            height,
            bft_secs,
            req.proposer_address,
            miss_bitmap,
            anchor,
        )?;
        if let Some(w) = &env.anchor {
            self.check_anchor_final(w).await?;
            if let Err(rejection) = self.check_anchor_checkpoint(state, &validated.anchor).await {
                self.checkpoint_refused(&validated.anchor, &rejection);
                return Err(rejection);
            }
            self.observe_anchor_checkpoint(&validated.anchor);
        }
        validated.forced = deadline(
            "forced singleton check",
            self.opts.engine_timeout,
            crate::engine::forced::verify_forced(
                self.engine(),
                crate::engine::forced::ForcedBuildContext {
                    expected: &validated.expected,
                    anchor_hash: validated.anchor.hash,
                },
                &validated.decision,
            ),
        )
        .await?;
        let verdict = deadline(
            "engine_newPayload",
            self.opts.engine_timeout,
            self.engine.new_payload(&validated.block),
        )
        .await?;
        match verdict {
            PayloadVerdict::Valid => {}
            PayloadVerdict::Invalid(reason) => return Err(Rejection::PayloadInvalid(reason)),
            PayloadVerdict::Syncing => return Err(Rejection::PayloadSyncing),
        }
        self.prefetch_fallback_keys(state, &validated.anchor).await?;
        Ok(Validated { executed: true, ..validated })
    }

    /// Distinguishes a canonical unsupported L1 header from a forged malformed witness.
    ///
    /// A number above the own finalized head is [`Rejection::AnchorNotFinal`] (CONS-3.3-5).
    pub(super) async fn check_header_format(&self, txs: &[Bytes]) -> Result<(), Rejection> {
        if let Some((number, raw)) = crate::envelope::undecodable_anchor(txs) {
            let hash = alloy_primitives::keccak256(&raw);
            match deadline(
                "L1 anchor header finality",
                self.opts.l1_timeout,
                own_finality(self.l1(), number, hash),
            )
            .await?
            {
                OwnFinality::NotFinal { .. } => return Err(Rejection::AnchorNotFinal { number }),
                OwnFinality::Canonical => {
                    let error = crate::l1::RawL1Header::from_raw(raw)
                        .expect_err("unrecognized header shape");
                    return Err(crate::l1::L1Error::UnsupportedHeaderFormat { number, error }.into());
                }
                // Not the own block: the caller's envelope decode error stands.
                OwnFinality::OffChain { .. } => {}
            }
        }
        Ok(())
    }

    /// ¹ Requires the anchor header of `w` to be final and canonical in the own L1 view.
    ///
    /// Any failure to confirm rejects at once and never waits (CONS-3.3-5, RECOV-8-5); only
    /// malformed own-L1 data needs repair.
    async fn check_anchor_final(&self, w: &AnchorWitness) -> Result<(), Rejection> {
        let number = w.l1_header.number();
        match deadline(
            "L1 finality check",
            self.opts.l1_timeout,
            own_finality(self.l1(), number, w.l1_header.hash()),
        )
        .await
        {
            Ok(OwnFinality::Canonical) => Ok(()),
            Ok(OwnFinality::NotFinal { .. } | OwnFinality::OffChain { .. }) => {
                Err(Rejection::AnchorNotFinal { number })
            }
            Err(error) if error.requires_dependency_repair() => Err(error),
            Err(error) => {
                tracing::warn!(number, %error, "own L1 cannot confirm the anchor's finality now");
                Err(Rejection::AnchorNotFinal { number })
            }
        }
    }

    /// Applies a refused checkpoint to this node's trust (CONS-3.4-16): above the parent it
    /// waits to compare; a conflicting hash revokes trust.
    pub(super) fn checkpoint_refused(&self, anchor: &AnchorState, rejection: &Rejection) {
        match rejection {
            Rejection::Rule(RuleViolation::CheckpointAboveParent { .. }) => {
                self.observe_anchor_checkpoint(anchor);
            }
            Rejection::Rule(RuleViolation::CheckpointConflict { .. }) => {
                self.revoke_checkpoint_trust(&rejection.to_string());
            }
            _ => {}
        }
    }
}
