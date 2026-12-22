//! The start of an empty store at a landed checkpoint s (DATA-5.4).
//!
//! The app derives its state after s from its own EL at s and its own finalized L1. CometBFT
//! bootstraps its stores at s from the trust root the start decision publishes
//! ([`super::start`]).

use super::{
    AbciError, App, check_stored_state,
    finalize::{Backoff, kept_fallback_keys},
    start::TrustRoot,
    within,
};
use crate::{
    ChainParams,
    engine::Engine,
    envelope::AnchorWitness,
    genesis::{BootstrapWitness, GenesisDoc, VerifiedGenesis, decode_bootstrap_state},
    l1::{L1Source, OwnFinality, header_at, layout::inbox, own_finality, verify_anchor_witness},
    recovery::{RecoveryBootstrap, RecoveryError, check_recovery_canonicality},
    rules::decode_extra_data_prefix,
    store::{AppState, ExecutionFloor, Signers},
    types::{AnchorState, ParentInfo},
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Installs the state after the landed checkpoint `trust`, which the start decision
    /// authenticated against the own EL and L1. Missing input is waited for. The state is saved
    /// last, so after a crash an empty store starts over.
    pub(super) async fn install_landed(
        &mut self,
        genesis: &GenesisDoc,
        trust: TrustRoot,
    ) -> Result<(), AbciError> {
        let epoch = self.connections.current();
        let mut backoff = Backoff::startup("the start at a landed checkpoint", trust.height);
        let (state, bootstrap) = loop {
            match self.landed_state(genesis, trust).await {
                Ok(derived) => break derived,
                Err(error) => {
                    self.await_startup_input(&mut backoff, "the landed state", error).await?
                }
            }
        };
        self.store.save_original_genesis(genesis)?;
        if let Some(bootstrap) = &bootstrap {
            self.store.save_recovery_bootstrap(bootstrap)?;
        }
        // The latest finalized checkpoint may be s itself, whose Comet block ID trust compares.
        self.store.save_comet_hash(trust.height, trust.hash)?;
        self.store.save(&state)?;
        tracing::info!(height = trust.height, el_hash = %trust.app_hash, "installed the app state at a landed checkpoint");
        self.state = Some(state);
        self.el_reconciled_epoch = Some(epoch);
        self.publish_state_metrics();
        self.trust.committed(self.state.as_ref().expect("installed state"));
        Ok(())
    }

    /// One attempt to derive the state after s from the own EL and the own finalized L1
    /// (DATA-5.4-2a), and the recovery sidecar to install with it.
    async fn landed_state(
        &self,
        genesis: &GenesisDoc,
        trust: TrustRoot,
    ) -> Result<(AppState, Option<RecoveryBootstrap>), AbciError> {
        let s = trust.height;
        let floor = ExecutionFloor { number: s, hash: trust.app_hash };
        let (fixed, witness) = verified_genesis(genesis, &self.params)?;
        self.check_execution_floor(floor).await?;
        let header = self.el_header(s).await?;
        let extra = decode_extra_data_prefix(&header.extra_data).map_err(|error| {
            AbciError::SafetyHalt(format!("block {s} carries no Etna extraData: {error}"))
        })?;
        let anchor = self.own_anchor(extra.anchor).await?;
        let bootstrap = match &witness {
            BootstrapWitness::Recovery(w) => Some(self.recovery_history(w).await?.0),
            BootstrapWitness::Initial(_) => None,
        };
        let below = self.el_header(s - 1).await?;
        let base_fee = header.base_fee_per_gas.filter(|_| below.hash_slow() == header.parent_hash);
        let Some(base_fee) = base_fee else {
            return Err(AbciError::SafetyHalt(format!(
                "the own EL's block {s} has no base fee or another parent than its block {}",
                s - 1
            )));
        };
        let parent = ParentInfo {
            number: s,
            hash: floor.hash,
            timestamp: header.timestamp,
            gas_limit: header.gas_limit,
            gas_used: header.gas_used,
            base_fee,
            difficulty: header.difficulty,
            grandparent_timestamp: below.timestamp,
        };
        let mut state = fixed.start_state(genesis.chain_id.clone(), parent, anchor);
        state.last_height = s;
        state.last_comet_hash = trust.hash;
        state.execution_floor = Some(floor);
        let (set, after, anchored) = self.decide_signers(&state, s).await?;
        state.next_validators = set.members;
        state.signers = Signers { next: None, after };
        state.fallback_keys = kept_fallback_keys(&state, anchored);
        check_stored_state(&state, &self.params)?;
        Ok((state, bootstrap))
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
