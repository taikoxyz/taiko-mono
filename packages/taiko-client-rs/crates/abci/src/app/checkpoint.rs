//! Checkpoint ancestry: an anchor's proven `lastCheckpoint` must name a block of this node's
//! committed chain.

use alloy_primitives::B256;

use super::{App, deadline, validate::Rejection};
use crate::{
    engine::{Engine, EngineError},
    l1::L1Source,
    rules::RuleViolation,
    store::AppState,
    types::AnchorState,
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Checks `anchor`'s proven `lastCheckpoint` against the local chain.
    ///
    /// A missing or unreachable EL block is a retryable dependency, never a conflict, so the
    /// verdict is the same on every node that holds the chain.
    pub(super) async fn check_anchor_checkpoint(
        &self,
        state: &AppState,
        anchor: &AnchorState,
    ) -> Result<(), Rejection> {
        let inbox = &anchor.inbox;
        let (height, hash) = (inbox.last_checkpoint_height, inbox.last_checkpoint_hash);
        // Refused before the read: the EL need not hold a block above the parent.
        if height > state.last_height {
            return Err(RuleViolation::CheckpointAboveParent {
                checkpoint: height,
                parent: state.last_height,
            }
            .into());
        }
        let local = self.local_block_hash(state, height).await?;
        if hash != local {
            return Err(RuleViolation::CheckpointConflict { height, proven: hash, local }.into());
        }
        Ok(())
    }

    /// The local chain's block hash at committed height `number`, from `state` or the EL.
    async fn local_block_hash(&self, state: &AppState, number: u64) -> Result<B256, Rejection> {
        if number == state.last_height {
            return Ok(state.parent.hash);
        }
        if number == state.genesis.genesis_height {
            return Ok(state.genesis.genesis_hash);
        }
        let header = deadline(
            "EL header read",
            self.opts.engine_timeout,
            self.engine.header_by_number(number),
        )
        .await?
        .ok_or(Rejection::LocalBlockMissing(number))?;
        if header.number != number {
            return Err(
                EngineError::HeaderNumberMismatch { requested: number, got: header.number }.into()
            );
        }
        Ok(header.hash_slow())
    }
}
