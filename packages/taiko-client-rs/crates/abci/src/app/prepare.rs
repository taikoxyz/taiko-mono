//! `PrepareProposal`: authenticate the anchor and ask the EL to build from its pool.

use std::future::Future;

use crate::wire::{request, response};
use alloy_primitives::{Address, Bytes};

use super::{
    AbciError, App, deadline,
    last_commit::last_commit_signers,
    unix_secs,
    validate::{Rejection, check_anchor, check_execution_size, expected_header},
};
use crate::{
    engine::Engine,
    envelope::{AnchorWitness, EtnaEnvelope},
    l1::{L1Error, L1Source, header_at, layout::inbox, verify_anchor_witness},
    metrics::{AbciMetrics, set_u64},
    rules,
    store::AppState,
    types::AnchorState,
};

/// What [`App::select_proposal`] settles before anything reads the EL.
struct Selection {
    /// The addresses of the set that signs the parent, in CometBFT order.
    signers: Vec<Address>,
    /// Which of them the request's `local_last_commit` counts as committed.
    committed: Vec<bool>,
    /// The anchor witness, when the anchor moves or at `H0`.
    anchor: Option<AnchorWitness>,
    /// The anchor the block carries; the block's ruleset and stop are checked under it.
    anchor_state: AnchorState,
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `PrepareProposal`: one envelope, or an empty placeholder when the node cannot or
    /// must not propose (a liveness pause).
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
                        Ok(self.propose(state, &req, selection).await)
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
        let (signers, committed) = last_commit_signers(state, votes)?;
        if self.superseded {
            return Err(Rejection::ChainSuperseded);
        }
        let height = req.height.value();
        let bft_secs = unix_secs(req.time);
        let finalized = self.l1_read("L1 finalized read", self.l1.finalized_number()).await?;
        set_u64(AbciMetrics::l1_finality_lag(), finalized.saturating_sub(state.anchor.number));
        let n = self.anchor_to_propose(state, height, finalized, bft_secs).await?;
        let (anchor, anchor_state) = self.select_anchor(state, height, n, bft_secs).await?;
        Ok(Selection { signers, committed, anchor, anchor_state })
    }

    /// Builds the encoded envelope for `selection` once the committed parent is on the EL.
    async fn propose(
        &self,
        state: &AppState,
        req: &request::PrepareProposal,
        selection: Selection,
    ) -> Result<Bytes, Rejection> {
        let Selection { signers, committed, anchor, anchor_state } = selection;
        self.check_selected_checkpoint(state, anchor.as_ref(), &anchor_state).await?;
        let params = &self.params;
        let height = req.height.value();
        self.prefetch_fallback_keys(state, &anchor_state).await?;
        let miss_bitmap = self.miss_bitmap(state, &signers, &committed).await?;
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
            state.max_anchor_age,
        )?;
        let block = deadline(
            "engine block build",
            self.opts.engine_timeout,
            self.engine.build_block(
                state.parent.hash,
                rules::payload_attributes(&expected, anchor_state.hash, None),
            ),
        )
        .await?;
        rules::check_header(&block.header, &expected).map_err(Rejection::BuiltHeader)?;
        encode_proposal(EtnaEnvelope { block, anchor }, req.max_tx_bytes)
    }

    /// The L1 block the next block anchors at.
    ///
    /// The parent's anchor is kept unless it no longer serves the block (moved to the own
    /// finalized block) or the height is an anchor-interval multiple (moved to a finalized block
    /// seen at least `anchor_hold` ago).
    async fn anchor_to_propose(
        &self,
        state: &AppState,
        height: u64,
        finalized: u64,
        bft_secs: u64,
    ) -> Result<u64, Rejection> {
        let parent = &state.anchor;
        if state.start_height().checked_add(1) == Some(height) {
            return Ok(parent.number.max(finalized));
        }
        if finalized <= parent.number {
            return Ok(parent.number);
        }
        let max_age = state.max_anchor_age;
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
        Ok(self
            .l1
            .settled_finalized_above(parent.number, finalized, self.opts.anchor_hold)
            .unwrap_or_else(|| {
                tracing::debug!(
                    height,
                    parent = parent.number,
                    finalized,
                    "holding the parent anchor"
                );
                parent.number
            }))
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
    /// anchor.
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

    /// A candidate anchored at L1 block `n`: its witness when needed, and the anchor it proves or
    /// inherits, checked by [`check_anchor`].
    async fn anchor_candidate(
        &self,
        state: &AppState,
        height: u64,
        n: u64,
    ) -> Result<(Option<AnchorWitness>, AnchorState), Rejection> {
        let (witness, anchor) =
            if n != state.anchor.number || state.start_height().checked_add(1) == Some(height) {
                let (witness, anchor) = self.anchor_witness(n).await?;
                (Some(witness), anchor)
            } else {
                (None, state.anchor.clone())
            };
        let anchor =
            check_anchor(&state.chain_context(), &self.params, height, state.generation, anchor)?;
        Ok((witness, anchor))
    }

    /// The anchor witness at L1 block `n` and the anchor it proves.
    async fn anchor_witness(&self, n: u64) -> Result<(AnchorWitness, AnchorState), Rejection> {
        let cached = self
            .preparation_cache()
            .anchor
            .as_ref()
            .filter(|(witness, _)| witness.l1_header.number() == n)
            .cloned();
        let slots = inbox::anchor_slots();
        let header = self.l1_read("L1 header read", header_at(self.l1(), n));
        let proof =
            self.l1_read("inbox proof read", self.l1.account_witness(self.params.inbox, &slots, n));
        let witness = if let Some(cached) = cached {
            let l1_header = header.await?;
            if l1_header.hash() == cached.0.l1_header.hash() {
                return Ok(cached);
            }
            AnchorWitness { l1_header, inbox: proof.await? }
        } else {
            let (l1_header, inbox) = tokio::try_join!(header, proof)?;
            AnchorWitness { l1_header, inbox }
        };
        let anchor =
            verify_anchor_witness(&witness, self.params.inbox).map_err(Rejection::OwnWitness)?;
        self.preparation_cache().anchor = Some((witness.clone(), anchor.clone()));
        Ok((witness, anchor))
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
fn encode_proposal(envelope: EtnaEnvelope, max_tx_bytes: i64) -> Result<Bytes, Rejection> {
    check_execution_size(&envelope.block)?;
    let bytes = envelope.encode();
    if !i64::try_from(bytes.len()).is_ok_and(|len| len <= max_tx_bytes) {
        return Err(Rejection::Oversize { len: bytes.len(), max: max_tx_bytes });
    }
    Ok(bytes)
}
