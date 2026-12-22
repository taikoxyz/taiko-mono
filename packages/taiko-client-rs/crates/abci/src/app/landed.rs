//! The start of an empty store at a landed checkpoint s (DATA-5.4).
//!
//! The app derives its state after s from its own EL at s and its own finalized L1. CometBFT
//! bootstraps its stores at s from the trust root the start decision publishes
//! ([`super::start`]).

use super::{
    AbciError, App, check_stored_state, finalize::kept_fallback_keys, start::TrustRoot, within,
};
use crate::{
    ChainParams,
    engine::Engine,
    envelope::AnchorWitness,
    genesis::{
        BootstrapWitness, GenesisDoc, VerifiedGenesis, decode_bootstrap_state,
        verify_original_genesis,
    },
    l1::{L1Source, OwnFinality, header_at, layout::inbox, own_finality, verify_anchor_witness},
    recovery::{RecoveryError, check_recovery_canonicality},
    store::{ExecutionFloor, Signers},
    types::{AnchorState, ParentInfo},
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Installs the state after the landed checkpoint `trust`, whose own-L1 `anchor` and EL block
    /// `parent` the start decision authenticated (DATA-5.4-2a). The state is saved last, so after a
    /// crash an empty store starts over.
    pub(super) async fn install_landed(
        &mut self,
        genesis: &GenesisDoc,
        trust: TrustRoot,
        anchor: &AnchorState,
        parent: &ParentInfo,
    ) -> Result<(), AbciError> {
        let s = trust.height;
        let fixed = verify_original_genesis(genesis, &self.params)?;
        let mut state = fixed.start_state(genesis.chain_id.clone(), parent.clone(), anchor.clone());
        state.last_height = s;
        state.last_comet_hash = trust.hash;
        state.execution_floor = Some(ExecutionFloor { number: s, hash: trust.app_hash });
        let (set, after, anchored) = self.decide_signers(&state, s).await?;
        state.next_validators = set.members;
        state.signers = Signers { next: None, after };
        state.fallback_keys = kept_fallback_keys(&state, anchored);
        check_stored_state(&state, &self.params)?;
        // The latest finalized checkpoint may be s itself, whose Comet block ID trust compares.
        self.store.save_comet_hash(s, trust.hash)?;
        self.install(genesis, state)
    }

    /// Checks the L1 evidence of a verified genesis document against the own finalized L1: its
    /// L1 headers final and canonical there and, for a recovery, its generation record and c's
    /// landing still current. `Ok(Err(reason))` when the own L1 contradicts it; an L1 block that
    /// is not final yet is missing data.
    pub(super) async fn check_genesis_on_own_l1(
        &self,
        fixed: &VerifiedGenesis,
        witness: &BootstrapWitness,
    ) -> Result<Result<(), String>, AbciError> {
        let limit = self.opts.l1_timeout;
        match witness {
            BootstrapWitness::Initial(_) => {
                for header in &fixed.l1_headers {
                    let (number, hash) = (header.number(), header.hash());
                    let finality = own_finality(self.l1(), number, hash);
                    match within("genesis header finality", limit, finality).await? {
                        OwnFinality::Canonical => {}
                        OwnFinality::NotFinal { .. } => {
                            return Err(AbciError::GenesisNotFinal { number, hash });
                        }
                        OwnFinality::OffChain { .. } => {
                            return Ok(Err(format!(
                                "genesis L1 block {number} is not on the own L1"
                            )));
                        }
                    }
                }
            }
            BootstrapWitness::Recovery(w) => {
                let check = check_recovery_canonicality(self.l1(), &self.params, w);
                match within("recovery evidence check", limit, async {
                    Ok::<_, AbciError>(check.await)
                })
                .await?
                {
                    Ok(()) => {}
                    Err(RecoveryError::Invalid(reason)) => {
                        return Ok(Err(format!(
                            "the recovery evidence fails on the own L1: {reason}"
                        )));
                    }
                    Err(error) => return Err(error.into()),
                }
            }
        }
        Ok(Ok(()))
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
        verify_anchor_witness(&AnchorWitness { l1_header, inbox }, self.params.inbox).map_err(
            |error| {
                AbciError::SafetyHalt(format!(
                    "the own L1's Inbox proof at {number} fails: {error}"
                ))
            },
        )
    }
}

/// What the original genesis document `doc` verifies to without I/O, and the bootstrap witness it
/// embeds.
pub(super) fn verified_genesis(
    doc: &GenesisDoc,
    params: &ChainParams,
) -> Result<(VerifiedGenesis, BootstrapWitness), crate::GenesisError> {
    let fixed = crate::genesis::verify_original_genesis(doc, params)?;
    let app_state = serde_json::to_vec(&doc.app_state).expect("the app state serializes");
    let witness = decode_bootstrap_state(&app_state).expect("a verified genesis document decodes");
    Ok((fixed, witness))
}
