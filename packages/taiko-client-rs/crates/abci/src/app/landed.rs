//! The start of an empty store two blocks below a landed checkpoint s (DATA-5.4).
//!
//! The app derives its state after s − 2 from its own EL there and its own finalized L1. CometBFT
//! bootstraps its stores at the same height from the trust root the start decision publishes
//! ([`super::start`]).

use super::{AbciError, App, check_stored_state, finalize::kept_fallback_keys, within};
use crate::{
    engine::Engine,
    envelope::AnchorWitness,
    generation::GenerationStart,
    l1::{
        L1Source, OwnFinality, header_at, layout::inbox, mpt::proves_no_account, own_finality,
        verify_anchor_witness, witness::anchor_state,
    },
    store::{Signers, TrustRoot},
    types::{AnchorState, InboxFacts, ParentInfo},
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Installs the state after `trust`'s height, whose own-L1 `anchor` and EL block `parent` the
    /// start decision authenticated (DATA-5.4-2a). The state is saved last, so after a crash an
    /// empty store starts over.
    pub(super) async fn install_landed(
        &mut self,
        start: &GenerationStart,
        trust: TrustRoot,
        anchor: &AnchorState,
        parent: &ParentInfo,
    ) -> Result<(), AbciError> {
        let mut state = start.state(parent.clone(), anchor.clone());
        state.last_height = trust.height;
        state.trust_root = Some(trust);
        let (set, after, anchored) = self.decide_signers(&state, trust.height).await?;
        state.next_validators = set.members;
        state.signers = Signers { next: None, after };
        state.fallback_keys = kept_fallback_keys(&state, anchored);
        check_stored_state(&state, &self.params)?;
        self.install(&start.doc, state)
    }

    /// The anchor at own-L1 block `number`: its header and the Inbox facts proven at it. A block
    /// above the own finalized one waits; a proof that fails against the own header halts.
    pub(super) async fn own_anchor(&self, number: u64) -> Result<AnchorState, AbciError> {
        let limit = self.opts.l1_timeout;
        let l1_header = within("L1 header read", limit, header_at(self.l1(), number)).await?;
        let finality = own_finality(self.l1(), number, l1_header.hash());
        match within("L1 finality", limit, finality).await? {
            OwnFinality::Canonical => {}
            OwnFinality::NotFinal { finalized } => {
                return Err(AbciError::L1Pending(format!(
                    "L1 block {number} is above the own finalized {finalized}"
                )));
            }
            OwnFinality::OffChain { .. } => {
                return Err(AbciError::SafetyHalt(format!(
                    "the own L1 changed its block {number} while it was read"
                )));
            }
        }
        let slots = inbox::anchor_slots();
        let proof = self.l1.account_witness(self.params.inbox, &slots, number);
        let inbox = within("Inbox proof read", limit, proof).await?;
        // Every slot of an address without an account is zero, so no start is written there.
        if proves_no_account(l1_header.state_root(), self.params.inbox, &inbox.account_proof) {
            return Ok(anchor_state(&l1_header, InboxFacts::default()));
        }
        verify_anchor_witness(&AnchorWitness { l1_header, inbox }, self.params.inbox).map_err(
            |error| {
                AbciError::SafetyHalt(format!(
                    "the own L1's Inbox proof at {number} fails: {error}"
                ))
            },
        )
    }
}
