//! The state a generation starts from, installed before CometBFT connects, and `InitChain`, which
//! must name it.

use alloy_consensus::Header;
use alloy_primitives::B256;

use super::{
    AbciError, App, ErrorClass, app_hash, at_generation_start, classify, contradiction_halt,
    finalize::Backoff, within,
};
use crate::{
    engine::Engine,
    generation::GenerationStart,
    genesis::{GenesisConsensusParams, GenesisDoc},
    l1::L1Source,
    store::AppState,
    types::ParentInfo,
    wire::{request, response},
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Installs the state at the generation's `start`. The EL takes the settled start block in
    /// place of its own.
    pub(super) async fn install_start(&mut self, start: &GenerationStart) -> Result<(), AbciError> {
        let mut backoff = Backoff::startup("the generation's start", start.start_height());
        let parent = loop {
            match self.start_parent(start).await {
                Ok(parent) => break parent,
                Err(error) => {
                    self.await_startup_input(&mut backoff, "the start block", error).await?
                }
            }
        };
        self.install(&start.doc, start.state(parent, start.anchor.clone()))
    }

    /// Saves the genesis document, then `state`, and serves it.
    pub(super) fn install(
        &mut self,
        genesis: &GenesisDoc,
        state: AppState,
    ) -> Result<(), AbciError> {
        self.store.save_original_genesis(genesis)?;
        self.store.save(&state)?;
        tracing::info!(
            chain_id = %state.chain_id,
            height = state.last_height,
            el_hash = %state.parent.hash,
            "installed the start state"
        );
        self.state = Some(state);
        self.publish_state_metrics();
        Ok(())
    }

    /// The generation's start block, once the EL serves it, as the parent of the first block.
    async fn start_parent(&self, start: &GenerationStart) -> Result<ParentInfo, AbciError> {
        let (number, hash) = (start.start_height(), start.start_hash());
        self.sync_el_to("EL sync to the generation's start", number, hash).await?;
        let header = self.el_header(number).await?;
        if start.recovery.is_none() {
            self.check_switch_header(&start.genesis, &header)?;
        }
        let found = header.hash_slow();
        if found != hash {
            return Err(AbciError::SafetyHalt(format!(
                "execution engine serves {found} at {number}, expected hash {hash}"
            )));
        }
        let grandparent_timestamp = if let Some(below) = number.checked_sub(1) {
            let parent = self.el_header(below).await?;
            if parent.hash_slow() != header.parent_hash {
                return Err(AbciError::SafetyHalt(format!(
                    "the own EL's block {number} has another parent than its block {below}"
                )));
            }
            parent.timestamp
        } else {
            0
        };
        Ok(parent_info(&header, hash, grandparent_timestamp))
    }

    /// Handles `InitChain`, which CometBFT sends while the app reports height 0: the request must
    /// name the installed genesis document. Answers the start's app hash.
    pub(super) fn init_chain(
        &self,
        req: request::InitChain,
    ) -> Result<response::InitChain, AbciError> {
        let state = self.state.as_ref().ok_or(AbciError::Uninitialized("InitChain"))?;
        if !at_generation_start(state) {
            return Err(AbciError::AlreadyInitialized);
        }
        let genesis = self.store.load_original_genesis()?;
        if !genesis.is_some_and(|genesis| names(&req, &genesis, state)) {
            return Err(AbciError::GenesisMismatch);
        }
        Ok(response::InitChain {
            consensus_params: None,
            validators: vec![],
            app_hash: app_hash(state),
        })
    }

    /// Handles a failed startup attempt by its [`classify`] class: missing data waits
    /// out `backoff` for a retry; anything else fails.
    pub(super) async fn await_startup_input(
        &self,
        backoff: &mut Backoff,
        method: &'static str,
        error: AbciError,
    ) -> Result<(), AbciError> {
        match classify(&error) {
            ErrorClass::MissingData => {
                backoff.wait(method, &error.to_string()).await;
                Ok(())
            }
            ErrorClass::Contradiction => Err(contradiction_halt(error)),
            ErrorClass::Other => Err(error),
        }
    }

    /// The EL's canonical header at `number`; a missing block is [`AbciError::ElBlockMissing`].
    pub(super) async fn el_header(&self, number: u64) -> Result<Header, AbciError> {
        within("EL header read", self.opts.engine_timeout, self.engine.header_by_number(number))
            .await?
            .ok_or(AbciError::ElBlockMissing(number))
    }
}

/// `header`, whose hash is `hash`, as the parent of the next block.
pub(super) fn parent_info(header: &Header, hash: B256, grandparent_timestamp: u64) -> ParentInfo {
    ParentInfo {
        number: header.number,
        hash,
        timestamp: header.timestamp,
        gas_limit: header.gas_limit,
        gas_used: header.gas_used,
        base_fee: header.base_fee_per_gas.unwrap_or(0),
        difficulty: header.difficulty,
        grandparent_timestamp,
    }
}

/// Whether every field `InitChain` represents is the one of `genesis`, whose state is `state`.
fn names(req: &request::InitChain, genesis: &GenesisDoc, state: &AppState) -> bool {
    let mut validators: Vec<_> =
        req.validators.iter().map(|v| (v.pub_key, v.power.value())).collect();
    validators.sort_unstable();
    let mut expected = state.next_validators.clone();
    expected.sort_unstable();
    validators == expected &&
        req.chain_id == genesis.chain_id &&
        req.initial_height.value() == state.last_height + 1 &&
        req.consensus_params == GenesisConsensusParams::abci() &&
        req.time.to_rfc3339() == genesis.genesis_time &&
        req.app_state_bytes.is_empty()
}

#[cfg(test)]
impl<L: L1Source, E: Engine> App<L, E> {
    pub(crate) async fn start_and_init(
        &mut self,
        req: request::InitChain,
    ) -> Result<response::InitChain, AbciError> {
        if self.state.is_none() {
            let frontier = self.own_anchor(self.l1.finalized_number().await?).await?;
            let start =
                crate::generation::read_generation_start(self.l1(), &self.params, &frontier)
                    .await
                    .expect("the test L1 holds the generation's start");
            self.install_start(&start).await?;
        }
        self.init_chain(req)
    }
}
