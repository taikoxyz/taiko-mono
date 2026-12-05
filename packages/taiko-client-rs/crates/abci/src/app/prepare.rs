//! `PrepareProposal`: authenticate the L1 witnesses, build a valid minimum proposal, then try
//! to include optional transactions within the remaining time and size limits.

use std::future::Future;

use crate::wire::{request, response};
use alloy_consensus::Transaction;
use alloy_primitives::Bytes;

use super::{
    AbciError, App, deadline,
    last_commit::extended_committed_flags,
    unix_secs,
    validate::{
        Candidate, Rejection, check_candidate_anchor, check_execution_size, expected_header,
    },
};
use crate::{
    engine::Engine,
    envelope::{AnchorWitness, EtnaEnvelope, ForcedWitness},
    forced::{self, ForcedContext, ForcedDecision, ForcedEntry},
    l1::{L1Error, L1Source, header_at, layout::inbox, verify_anchor_witness},
    metrics::{AbciMetrics, set_u64},
    rules,
    store::AppState,
    types::AnchorState,
};

/// Proposer policy: maximum encoded transaction bytes selected for a forced-first mixed
/// candidate. The block size bound is checked separately.
const MIXED_TX_SELECTION_BYTES: u64 = 128 * 1024;

/// Leave time to return the encoded fallback before the enclosing preparation deadline.
const PROPOSAL_RETURN_MARGIN: std::time::Duration = std::time::Duration::from_millis(10);

/// What [`App::select_proposal`] settles before anything reads the EL.
struct Selection {
    /// Which of the parent's signers the request's `local_last_commit` counts as committed.
    committed: Vec<bool>,
    /// The own L1's finalized block number.
    finalized: u64,
    /// The anchor witness, when the anchor moves or at `H0`.
    anchor: Option<AnchorWitness>,
    /// The anchor the block carries; the block's ruleset and stop are checked under it.
    anchor_state: AnchorState,
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `PrepareProposal`: one envelope, or an empty placeholder when the node cannot or
    /// must not propose (a liveness pause, RECOV-8-10).
    ///
    /// Selection reads only the own L1, so an unknown ruleset or a planned stop never touches the
    /// EL. Everything runs within `prepare_timeout`. Only failures that need dependency repair
    /// ([`Rejection::requires_dependency_repair`]) halt.
    pub(super) async fn prepare_proposal(
        &mut self,
        req: request::PrepareProposal,
    ) -> Result<response::PrepareProposal, AbciError> {
        let prepare_deadline = tokio::time::Instant::now() + self.opts.prepare_timeout;
        let height = req.height.value();
        let built = match &self.state {
            None => return Err(AbciError::Uninitialized("PrepareProposal")),
            Some(state) => {
                let preparation = async {
                    let selection = match self.select_proposal(state, &req).await {
                        Ok(selection) => selection,
                        Err(rejection) => return Ok::<_, AbciError>(Err(rejection)),
                    };
                    if self.preparation_execution_parent_ready(state).await? {
                        Ok(self.propose(state, &req, selection, prepare_deadline).await)
                    } else {
                        Ok(Err(Rejection::LocalBlockMissing(state.last_height)))
                    }
                };
                match tokio::time::timeout_at(prepare_deadline, preparation).await {
                    Ok(result) => result?,
                    Err(_) => Err(Rejection::Timeout("PrepareProposal")),
                }
            }
        };
        let txs = match built {
            Ok(envelope) => {
                tracing::debug!(height, bytes = envelope.len(), "proposal built");
                AbciMetrics::proposals_built().inc();
                self.clear_halt();
                vec![envelope.0]
            }
            Err(rejection) => {
                if rejection.requires_dependency_repair() {
                    return Err(AbciError::SafetyHalt(rejection.to_string()));
                }
                AbciMetrics::proposals_placeholder().inc();
                self.note_rejection("PrepareProposal", height, &rejection);
                vec![]
            }
        };
        Ok(response::PrepareProposal { txs })
    }

    /// Selects the anchor, ruleset and stop of the block at `req.height` from the request and the
    /// own L1 alone, before anything reads the EL.
    async fn select_proposal(
        &self,
        state: &AppState,
        req: &request::PrepareProposal,
    ) -> Result<Selection, Rejection> {
        let votes = req.local_last_commit.as_ref().map_or(&[][..], |commit| &commit.votes);
        let committed = extended_committed_flags(&state.parent_signers, votes)?;
        if self.superseded {
            return Err(Rejection::ChainSuperseded);
        }
        let height = req.height.value();
        let bft_secs = unix_secs(req.time);
        let finalized = self.l1_read("L1 finalized read", self.l1.finalized_number()).await?;
        set_u64(AbciMetrics::l1_finality_lag(), finalized.saturating_sub(state.anchor.number));
        let n = self.anchor_to_propose(state, height, finalized, bft_secs).await?;
        let (anchor, anchor_state) = self.select_anchor(state, height, n, bft_secs).await?;
        Ok(Selection { committed, finalized, anchor, anchor_state })
    }

    /// Builds the encoded envelope for `selection` once the committed parent is on the EL.
    ///
    /// A mandatory-only block (with any singleton skip evidence) is built first; optional
    /// transactions are then tried within the remaining budget, falling back to the minimum.
    async fn propose(
        &self,
        state: &AppState,
        req: &request::PrepareProposal,
        selection: Selection,
        prepare_deadline: tokio::time::Instant,
    ) -> Result<Bytes, Rejection> {
        let Selection { committed, finalized, mut anchor, mut anchor_state } = selection;
        self.check_selected_checkpoint(state, anchor.as_ref(), &anchor_state).await?;
        let params = &self.params;
        let height = req.height.value();
        let bft_secs = unix_secs(req.time);
        let index = state.forced_cursor;
        let entry = if index < anchor_state.inbox.forced_inclusion_tail {
            match self.forced_entry(&anchor_state, index).await {
                Ok(entry) => Some(entry),
                // CONS-3.3-4, FI-7.2-2: a kept anchor whose forced witness the own L1 cannot
                // serve (e.g. pruned state) moves to the own finalized block.
                Err(error @ (Rejection::L1(_) | Rejection::Timeout(_)))
                    if anchor.is_none() &&
                        finalized > state.anchor.number &&
                        !error.requires_dependency_repair() =>
                {
                    tracing::info!(
                        height,
                        parent_anchor = state.anchor.number,
                        finalized,
                        %error,
                        "no forced witness under the parent's anchor; moving the anchor"
                    );
                    (anchor, anchor_state) =
                        self.choose_anchor(state, height, finalized, bft_secs).await?;
                    Some(self.forced_entry(&anchor_state, index).await?)
                }
                Err(error) => return Err(error),
            }
        } else {
            None
        };
        self.prefetch_fallback_keys(state, &anchor_state).await?;
        let miss_bitmap = self.miss_bitmap(state, &committed).await?;
        let expected = expected_header(
            &state.chain_context(),
            params,
            height,
            &anchor_state,
            unix_secs(req.time),
            req.proposer_address,
            miss_bitmap,
        )?;
        rules::check_anchor_freshness(
            expected.timestamp,
            anchor_state.timestamp,
            state.timing.max_anchor_age,
        )?;
        let due = entry.as_ref().is_some_and(|entry| {
            forced::is_due(
                entry.proven.timestamp,
                state.timing.forced_inclusion_delay,
                anchor_state.timestamp,
            )
        });
        let pre_due = entry.as_ref().filter(|_| !due).map(|entry| entry.proven);
        let forced = if let Some(entry) = entry {
            let tx = if due { self.forced_transaction(entry.proven).await? } else { Bytes::new() };
            Some(ForcedWitness { index, entry: entry.witness, tx })
        } else {
            None
        };
        let context = ForcedContext {
            cursor: state.forced_cursor,
            anchor: &anchor_state,
            delay: state.timing.forced_inclusion_delay,
            inbox: params.inbox,
            l2_chain_id: params.l2_chain_id,
            block_gas_limit: params.block_gas_limit,
        };
        let canonical = forced.as_ref().and_then(|w| {
            forced::decode_eligible(&w.tx, params.l2_chain_id, params.block_gas_limit)
        });
        // Complete the mandatory build first: a cancelled optional EL RPC may leave its build
        // running.
        let minimum_list =
            protocol::shasta::encode_transactions(&canonical.iter().cloned().collect::<Vec<_>>());
        let minimum = deadline(
            "mandatory block build",
            self.opts.engine_timeout,
            self.engine.build_block(
                expected.parent_hash,
                rules::payload_attributes(&expected, anchor_state.hash, Some(minimum_list)),
            ),
        )
        .await?;
        rules::check_header(&minimum.header, &expected).map_err(Rejection::BuiltHeader)?;
        let minimum_decision = forced::check(
            context,
            forced.as_ref(),
            minimum.transactions.first().map(|tx| tx.as_ref()),
        )?;
        // This build is the singleton probe: its empty result is the skip evidence.
        if matches!(minimum_decision, ForcedDecision::NeedsSkip { .. }) &&
            !minimum.transactions.is_empty()
        {
            return Err(crate::engine::forced::ForcedBuildError::Retained.into());
        }
        let minimum = encode_proposal(
            EtnaEnvelope { block: minimum, anchor: anchor.clone(), forced: forced.clone() },
            &minimum_decision,
            req.max_tx_bytes,
        )?;
        let canonical = if matches!(minimum_decision, ForcedDecision::NeedsSkip { .. }) {
            None
        } else {
            canonical.map(|tx| (tx, forced.as_ref().expect("pending witness").tx.len()))
        };
        let optional_deadline = prepare_deadline - PROPOSAL_RETURN_MARGIN;
        let optional = async {
            let canonical = if let Some(entry) = pre_due {
                let budget =
                    optional_deadline.saturating_duration_since(tokio::time::Instant::now()) / 4;
                let early = self.pre_due_admission(entry, budget).await;
                forced::decode_eligible(&early, params.l2_chain_id, params.block_gas_limit)
                    .map(|tx| (tx, early.len()))
            } else {
                canonical
            };
            let tx_list = if let Some((transaction, tx_bytes)) = canonical {
                let gas_limit = expected.gas_limit.saturating_sub(transaction.gas_limit());
                let max_bytes = MIXED_TX_SELECTION_BYTES.saturating_sub(tx_bytes as u64);
                let tail = if gas_limit == 0 || max_bytes == 0 {
                    Vec::new()
                } else {
                    let selected = deadline(
                        "pool selection",
                        self.opts.engine_timeout,
                        self.engine.pool_transactions(crate::engine::PoolSelection {
                            beneficiary: expected.beneficiary,
                            base_fee: expected.base_fee,
                            gas_limit,
                            max_bytes,
                            min_tip: 0,
                        }),
                    )
                    .await;
                    // Validators judge only the block, so a failed selection costs only the tail.
                    selected.unwrap_or_else(|error| {
                        tracing::warn!(
                            height,
                            reason = error.label(),
                            %error,
                            "pool selection failed; proposing the forced transaction alone"
                        );
                        AbciMetrics::proposal_fallbacks()
                            .with_label_values(&["pool_selection"])
                            .inc();
                        Vec::new()
                    })
                };
                Some(protocol::shasta::encode_transactions(
                    &std::iter::once(transaction).chain(tail).collect::<Vec<_>>(),
                ))
            } else {
                None
            };
            let block = deadline(
                "engine block build",
                self.opts.engine_timeout,
                self.engine.build_block(
                    state.parent.hash,
                    rules::payload_attributes(&expected, anchor_state.hash, tx_list),
                ),
            )
            .await?;
            rules::check_header(&block.header, &expected).map_err(Rejection::BuiltHeader)?;
            let decision = forced::check(
                context,
                forced.as_ref(),
                block.transactions.first().map(|tx| tx.as_ref()),
            )?;
            if matches!(decision, ForcedDecision::NeedsSkip { .. }) && decision != minimum_decision
            {
                // The mandatory build included this entry, so this omission cannot authorize a
                // skip.
                return Err(crate::engine::forced::ForcedBuildError::Retained.into());
            }
            encode_proposal(EtnaEnvelope { block, anchor, forced }, &decision, req.max_tx_bytes)
        };
        match tokio::time::timeout_at(optional_deadline, optional).await {
            Ok(Ok(built)) => Ok(built),
            Ok(Err(error)) if error.requires_dependency_repair() => Err(error),
            failed => {
                let reason = match failed {
                    Ok(Err(error)) => error.to_string(),
                    Err(_) => "optional work exhausted the preparation budget".into(),
                    Ok(Ok(_)) => unreachable!("successful build handled above"),
                };
                tracing::warn!(height, %reason, "proposing the completed mandatory-only block");
                AbciMetrics::proposal_fallbacks().with_label_values(&["optional_build"]).inc();
                Ok(minimum)
            }
        }
    }

    /// The L1 block the next block anchors at (CONS-3.3-4).
    ///
    /// The parent's anchor is kept unless it no longer serves the block (moved to the own
    /// finalized block) or the height is an anchor-interval multiple (moved to a finalized block
    /// seen at least `anchor_hold` ago, RECOV-8-5).
    async fn anchor_to_propose(
        &self,
        state: &AppState,
        height: u64,
        finalized: u64,
        bft_secs: u64,
    ) -> Result<u64, Rejection> {
        let parent = &state.anchor;
        if state.origin_height().checked_add(1) == Some(height) {
            return Ok(parent.number.max(finalized));
        }
        if finalized <= parent.number {
            return Ok(parent.number);
        }
        let max_age = state.timing.max_anchor_age;
        let timestamp = rules::block_timestamp(state.parent.timestamp, bft_secs, parent.timestamp);
        let serves = rules::check_anchor_freshness(timestamp, parent.timestamp, max_age).is_ok() &&
            rules::check_back_pressure(
                height,
                parent.inbox.last_checkpoint_height,
                self.params.unsettled_limit,
            )
            .is_ok();
        if !serves {
            return Ok(finalized);
        }
        if height.checked_rem(self.opts.anchor_interval).is_some_and(|rem| rem != 0) {
            let finalized_time = match self.finalized_timestamp(finalized).await {
                Ok(time) => time,
                Err(error) if error.requires_dependency_repair() => return Err(error),
                Err(error) => {
                    tracing::debug!(
                        height,
                        finalized,
                        %error,
                        "own finalized header unavailable; keeping the parent anchor"
                    );
                    return Ok(parent.number);
                }
            };
            if finalized_time.saturating_sub(parent.timestamp) <= max_age {
                return Ok(parent.number);
            }
            tracing::info!(
                height,
                parent_anchor = parent.number,
                finalized,
                "the own finalized L1 block is more than maxAnchorAge newer; moving the anchor"
            );
            return Ok(finalized);
        }
        Ok(self.l1.settled_finalized_above(parent.number, self.opts.anchor_hold).unwrap_or_else(
            || {
                tracing::debug!(
                    height,
                    parent = parent.number,
                    finalized,
                    "holding the parent anchor"
                );
                parent.number
            },
        ))
    }

    /// The L1 timestamp of the own `finalized` block `n`, read once per finality advance.
    async fn finalized_timestamp(&self, n: u64) -> Result<u64, Rejection> {
        if let Some((number, time)) = self.preparation_cache().finalized_time &&
            number == n
        {
            return Ok(time);
        }
        let header = self.l1_read("L1 finalized header read", header_at(self.l1(), n)).await?;
        let time = header.timestamp();
        self.preparation_cache().finalized_time = Some((n, time));
        Ok(time)
    }

    /// The anchor at L1 block `n`, selected and with its checkpoint ancestry checked.
    async fn choose_anchor(
        &self,
        state: &AppState,
        height: u64,
        n: u64,
        bft_secs: u64,
    ) -> Result<(Option<AnchorWitness>, AnchorState), Rejection> {
        let (witness, anchor) = self.select_anchor(state, height, n, bft_secs).await?;
        self.check_selected_checkpoint(state, witness.as_ref(), &anchor).await?;
        Ok((witness, anchor))
    }

    /// The anchor at L1 block `n` with its witness when it moves or at `H0`, and the block's
    /// ruleset and stop checked under it. Reads only the own L1.
    async fn select_anchor(
        &self,
        state: &AppState,
        height: u64,
        n: u64,
        bft_secs: u64,
    ) -> Result<(Option<AnchorWitness>, AnchorState), Rejection> {
        let (witness, anchor) = self.anchor_candidate(state, height, n).await?;
        rules::check_rules_schedule(
            anchor.inbox.rules_schedule,
            &state.parent,
            rules::block_timestamp(state.parent.timestamp, bft_secs, anchor.timestamp),
        )?;
        Ok((witness, anchor))
    }

    /// Checks the checkpoint ancestry of a selected anchor that carries a `witness`.
    ///
    /// A refusal is an alert ([`App::checkpoint_refused`]); the node never falls back to an older
    /// anchor (CONS-3.4-16).
    async fn check_selected_checkpoint(
        &self,
        state: &AppState,
        witness: Option<&AnchorWitness>,
        anchor: &AnchorState,
    ) -> Result<(), Rejection> {
        if witness.is_some() &&
            let Err(rejection) = self.check_anchor_checkpoint(state, anchor).await
        {
            self.checkpoint_refused(anchor, &rejection);
            return Err(rejection);
        }
        Ok(())
    }

    /// A candidate anchored at L1 block `n`: its witness when needed, and the anchor
    /// [`check_candidate_anchor`] proves or inherits.
    async fn anchor_candidate(
        &self,
        state: &AppState,
        height: u64,
        n: u64,
    ) -> Result<(Option<AnchorWitness>, AnchorState), Rejection> {
        let params = &self.params;
        let witness =
            if n != state.anchor.number || state.origin_height().checked_add(1) == Some(height) {
                let known = if n == state.anchor.number {
                    Some(state.anchor.clone())
                } else {
                    self.preparation_cache()
                        .anchor
                        .as_ref()
                        .filter(|witness| witness.l1_header.number() == n)
                        .and_then(|witness| verify_anchor_witness(witness, params.inbox).ok())
                };
                let witness = if let Some(known) =
                    known.filter(|anchor| state.forced_cursor < anchor.inbox.forced_inclusion_tail)
                {
                    // Prefetch the entry proof in parallel; the chosen root still keys reuse.
                    let (witness, _) = tokio::join!(
                        self.anchor_witness(n),
                        self.forced_entry(&known, state.forced_cursor),
                    );
                    witness?
                } else {
                    self.anchor_witness(n).await?
                };
                Some(witness)
            } else {
                None
            };
        let candidate = Candidate {
            anchor: witness.as_ref(),
            extra_generation: state.generation,
            extra_anchor: n,
        };
        let anchor = check_candidate_anchor(&state.chain_context(), params, height, &candidate)?;
        Ok((witness, anchor))
    }

    /// Attempts early inclusion within `budget`; the admission read may finish in the background.
    async fn pre_due_admission(&self, entry: ForcedEntry, budget: std::time::Duration) -> Bytes {
        let index = entry.index;
        match tokio::time::timeout(budget, self.forced_transaction(entry)).await {
            Ok(Ok(tx)) => tx,
            Ok(Err(error)) => {
                tracing::debug!(index, reason = error.label(), "pre-due admission unavailable");
                Bytes::new()
            }
            Err(_) => {
                tracing::debug!(index, "pre-due admission still pending");
                Bytes::new()
            }
        }
    }

    /// The anchor witness at L1 block `n`.
    async fn anchor_witness(&self, n: u64) -> Result<AnchorWitness, Rejection> {
        let cached = self
            .preparation_cache()
            .anchor
            .as_ref()
            .filter(|witness| witness.l1_header.number() == n)
            .cloned();
        let slots = inbox::anchor_slots();
        let header = self.l1_read("L1 header read", header_at(self.l1(), n));
        let proof =
            self.l1_read("inbox proof read", self.l1.account_witness(self.params.inbox, &slots, n));
        let witness = if let Some(cached) = cached {
            let l1_header = header.await?;
            if l1_header.hash() == cached.l1_header.hash() {
                return Ok(cached);
            }
            AnchorWitness { l1_header, inbox: proof.await? }
        } else {
            let (l1_header, inbox) = tokio::try_join!(header, proof)?;
            AnchorWitness { l1_header, inbox }
        };
        verify_anchor_witness(&witness, self.params.inbox).map_err(Rejection::OwnWitness)?;
        self.preparation_cache().anchor = Some(witness.clone());
        Ok(witness)
    }

    /// Runs one own-L1 read within the L1 deadline.
    async fn l1_read<T>(
        &self,
        what: &'static str,
        fut: impl Future<Output = Result<T, L1Error>>,
    ) -> Result<T, Rejection> {
        deadline(what, self.opts.l1_timeout, fut).await
    }
}

/// Encodes a proposal only if both the EL block and the complete CometBFT envelope fit.
fn encode_proposal(
    mut envelope: EtnaEnvelope,
    decision: &ForcedDecision,
    max_tx_bytes: i64,
) -> Result<Bytes, Rejection> {
    check_execution_size(&envelope.block)?;
    if matches!(decision, ForcedDecision::Ordinary | ForcedDecision::Included(_)) &&
        let Some(witness) = &mut envelope.forced
    {
        // The first transaction already proves inclusion; drop the duplicate bytes.
        witness.tx = Bytes::new();
    }
    let bytes = envelope.encode();
    if !i64::try_from(bytes.len()).is_ok_and(|len| len <= max_tx_bytes) {
        return Err(Rejection::Oversize { len: bytes.len(), max: max_tx_bytes });
    }
    Ok(bytes)
}
