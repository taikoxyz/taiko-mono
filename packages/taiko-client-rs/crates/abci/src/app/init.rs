//! `InitChain`: authenticate the bootstrap against the own L1 and EL, then persist the state.

use crate::wire::{request, response};

use alloy_consensus::Header;

use super::{
    AbciError, App, ErrorClass, app_hash, at_generation_start, classify, contradiction_halt,
    finalize::Backoff, within,
};
use crate::{
    ChainParams,
    engine::Engine,
    fallback::FallbackKeys,
    genesis::{
        BootstrapWitness, GenesisConsensusParams, GenesisDoc, GenesisError, GenesisExpectation,
        decode_bootstrap_state, named_fallback_keys, original_genesis_doc, verify_bootstrap,
    },
    key::ConsensusKey,
    l1::{L1Source, OwnFinality, ReadBounded, own_finality},
    recovery::{RecoveryBootstrap, RecoveryWitness, VerifiedBootstrap, recovery_parent},
    rules::RuleViolation,
    store::AppState,
    types::{GenesisRecord, ParentInfo},
};

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `InitChain`: verifies the genesis and persists the initial state.
    ///
    /// CometBFT re-sends `InitChain` while the app reports height 0; a re-sent request must
    /// re-verify to exactly the stored start state. Missing inputs keep the request pending.
    /// Success also counts as the EL reconcile of the current connection set. Answers the start's
    /// app hash, the same on every re-send.
    pub(super) async fn init_chain(
        &mut self,
        req: request::InitChain,
    ) -> Result<response::InitChain, AbciError> {
        let restart = match &self.state {
            None => false,
            Some(state) if at_generation_start(state) => true,
            Some(_) => return Err(AbciError::AlreadyInitialized),
        };
        let epoch = self.connections.current();
        let start = req.initial_height.value().saturating_sub(1);
        let mut backoff = Backoff::startup("InitChain", start);
        let (state, doc) = loop {
            match self.verify_genesis(&req).await {
                Ok(verified) => break verified,
                Err(error) => {
                    self.await_startup_input(&mut backoff, "genesis verification", error).await?
                }
            }
        };
        let start_hash = state.parent.hash;
        let answer = app_hash(&state);
        if restart && self.state.as_ref() != Some(&state) {
            return Err(AbciError::AlreadyInitialized);
        }
        // Recorded on every InitChain: later records are recomputed from it, and the document
        // goes into every state-sync snapshot this node serves.
        self.store.save_val_state(&state.val_state)?;
        self.store.save_original_genesis(&doc)?;
        if restart {
            tracing::info!(chain_id = %state.chain_id, "InitChain re-sent at genesis; re-verified");
        } else {
            self.store.save(&state)?;
            tracing::info!(
                chain_id = %state.chain_id,
                genesis_height = state.genesis.genesis_height,
                start_hash = %start_hash,
                l1_0 = state.genesis.l1_0,
                validators = req.validators.len(),
                "chain initialized"
            );
            self.state = Some(state);
            self.publish_state_metrics();
        }
        self.el_reconciled_epoch = Some(epoch);
        self.trust.committed(self.state.as_ref().expect("initialized state"));

        Ok(response::InitChain { consensus_params: None, validators: vec![], app_hash: answer })
    }

    /// Verifies an `InitChain` request and returns the state it starts and the original genesis
    /// document.
    ///
    /// The request must match exactly what the bootstrap evidence determines, then the inputs
    /// left to the own L1 and EL are acquired. A recovery's bootstrap sidecar is durable before
    /// the state is published.
    async fn verify_genesis(
        &self,
        req: &request::InitChain,
    ) -> Result<(AppState, GenesisDoc), AbciError> {
        let witness = decode_bootstrap_state(&req.app_state_bytes)?;
        let keys =
            named_fallback_keys(req.validators.iter().map(|v| v.pub_key)).ok_or_else(|| {
                AbciError::GenesisValidatorsMismatch(
                    "the validators are not a fallback key list: none, more than 128, or a key \
                 listed twice"
                        .into(),
                )
            })?;
        let (verified, expected) =
            verify_bootstrap(&witness, &self.params, keys).map_err(|error| match error {
                GenesisError::FallbackKeysMismatch { got, expected } => {
                    AbciError::GenesisValidatorsMismatch(format!(
                        "the validators' fallback key list {got} is not the generation record's \
                         {expected}"
                    ))
                }
                error => error.into(),
            })?;
        check_request(req, &expected, &self.params)?;
        let doc = original_genesis_doc(&witness, &verified, &expected)?;
        let chain_id = req.chain_id.clone();
        let BootstrapWitness::Recovery(w) = &witness else {
            for header in &verified.l1_headers {
                let (number, hash) = (header.number(), header.hash());
                match within(
                    "L1 finality check of the genesis header",
                    self.opts.l1_timeout,
                    own_finality(self.l1(), number, hash),
                )
                .await?
                {
                    OwnFinality::Canonical => {}
                    OwnFinality::NotFinal { .. } => {
                        return Err(AbciError::GenesisNotFinal { number, hash });
                    }
                    OwnFinality::OffChain { .. } => {
                        return Err(AbciError::SafetyHalt(
                            "genesis header differs from own finalized L1".into(),
                        ));
                    }
                }
            }
            let parent = self.genesis_parent(&verified.genesis).await?;
            let state = verified
                .start_state(chain_id, parent, verified.anchor.clone())
                .map_err(not_a_validator_set)?;
            return Ok((state, doc));
        };
        let mut backoff = Backoff::startup("recovery InitChain", verified.start_height());
        let (bootstrap, history) = loop {
            match self.recovery_inputs(w).await {
                Ok(inputs) => break inputs,
                // Unavailable inputs close readiness without rotating the signer session.
                Err(error) => {
                    self.await_startup_input(&mut backoff, "recovery history acquisition", error)
                        .await?
                }
            }
        };
        check_fallback_validators(&req.validators, &history.fallback_keys)?;
        let state = verified
            .start_state(chain_id, recovery_parent(w), history.anchor)
            .map_err(not_a_validator_set)?;
        self.store.save_recovery_bootstrap(&bootstrap)?;
        Ok((state, doc))
    }

    /// Handles a failed startup attempt by its [`classify`] class: missing data closes
    /// readiness and waits out `backoff` for a retry; anything else fails.
    pub(super) async fn await_startup_input(
        &self,
        backoff: &mut Backoff,
        method: &'static str,
        error: AbciError,
    ) -> Result<(), AbciError> {
        match classify(&error) {
            ErrorClass::MissingData => {
                let reason = error.to_string();
                self.trust.await_authentication(reason.clone());
                backoff.wait(method, &reason).await;
                Ok(())
            }
            ErrorClass::Contradiction => Err(contradiction_halt(error)),
            ErrorClass::Other => Err(error),
        }
    }

    /// One recovery acquisition attempt; returns the sidecar to store and what it authenticates.
    ///
    /// The historical anchor and generation key list come from a stored sidecar or the own L1; the
    /// EL must then serve c, its parent and c's state.
    async fn recovery_inputs(
        &self,
        w: &RecoveryWitness,
    ) -> Result<(RecoveryBootstrap, VerifiedBootstrap), AbciError> {
        within(
            "recovery own-L1 authentication",
            self.opts.l1_timeout,
            crate::recovery::check_recovery_canonicality(self.l1(), &self.params, w),
        )
        .await?;
        let (bootstrap, history) = self.recovery_history(w).await?;
        // The EL takes the settled block at c in place of its own.
        let (number, hash) = (w.el_header.number, w.el_header.hash_slow());
        self.sync_el_to("EL sync to the recovery start", number, hash).await?;
        if let Some(parent) = w.parent_headers.first() &&
            self.el_header(parent.number).await? != *parent
        {
            return Err(crate::RecoveryError::Unavailable(format!(
                "execution engine does not serve the authenticated parent of recovery start \
                 {number}"
            ))
            .into());
        }
        // The first recovered block executes on c's state: wait for it rather than halt on that
        // first execution.
        let state = self.engine.historical_state_available(hash);
        if !within("EL recovery start state read", self.opts.engine_timeout, state).await? {
            return Err(crate::RecoveryError::Unavailable(format!(
                "execution engine lacks the state of recovery start {number}"
            ))
            .into());
        }
        Ok((bootstrap, history))
    }

    /// The recovery sidecar of `w` and what it authenticates: the stored one, its historical
    /// anchor still final, or else one built from the own L1.
    pub(super) async fn recovery_history(
        &self,
        w: &RecoveryWitness,
    ) -> Result<(RecoveryBootstrap, VerifiedBootstrap), AbciError> {
        Ok(match self.store.load_recovery_bootstrap()? {
            Some(bootstrap) => {
                let history = bootstrap.verify(&self.params)?;
                if history.witness != *w {
                    return Err(AbciError::SafetyHalt(
                        "recovery request differs from immutable bootstrap".into(),
                    ));
                }
                let anchor = &history.anchor;
                match within(
                    "recovery historical finality",
                    self.opts.l1_timeout,
                    own_finality(self.l1(), anchor.number, anchor.hash),
                )
                .await?
                {
                    OwnFinality::Canonical => {}
                    OwnFinality::NotFinal { .. } => {
                        return Err(crate::RecoveryError::Unavailable(
                            "historical recovery anchor is not final".into(),
                        )
                        .into());
                    }
                    OwnFinality::OffChain { .. } => {
                        return Err(AbciError::SafetyHalt(
                            "historical recovery anchor changed".into(),
                        ));
                    }
                }
                (bootstrap, history)
            }
            None => {
                let anchor = within(
                    "recovery historical anchor",
                    self.opts.l1_timeout,
                    crate::recovery::historical_anchor(self.l1(), &self.params, w),
                )
                .await?;
                // Per-read deadlines only, so a deep log scan completes.
                let l1 = ReadBounded { l1: self.l1.clone(), limit: self.opts.list_read_timeout() };
                let keys = crate::recovery::generation_keys(&l1, &self.params, w).await?;
                crate::recovery::bootstrap_from(&self.params, w, anchor, keys)?
            }
        })
    }

    /// Makes sure the EL serves the authenticated Etna start block and summarizes it as the
    /// parent of `H_0`; any contradiction is a safety halt.
    async fn genesis_parent(&self, genesis: &GenesisRecord) -> Result<ParentInfo, AbciError> {
        let (number, hash) = (genesis.genesis_height, genesis.genesis_hash);
        self.sync_el_to("EL sync to the Etna start block", number, hash).await?;

        let header = self.el_header(number).await?;
        let found = header.hash_slow();
        if found != hash {
            return Err(AbciError::SafetyHalt(format!(
                "execution engine serves {found} at the Etna start {number}, expected hash {hash}"
            )));
        }
        self.check_switch_header(genesis, &header)?;
        let grandparent_timestamp = if let Some(parent_number) = number.checked_sub(1) {
            let parent = self.el_header(parent_number).await?;
            if parent.hash_slow() != header.parent_hash || parent.timestamp >= header.timestamp {
                return Err(AbciError::SafetyHalt(
                    "Etna start has inconsistent own-EL parent".into(),
                ));
            }
            parent.timestamp
        } else {
            0
        };
        Ok(ParentInfo {
            number,
            hash,
            timestamp: header.timestamp,
            gas_limit: header.gas_limit,
            gas_used: header.gas_used,
            base_fee: header.base_fee_per_gas.unwrap_or(0),
            difficulty: header.difficulty,
            grandparent_timestamp,
        })
    }

    /// The EL's canonical header at `number`; a missing block is [`AbciError::ElBlockMissing`].
    pub(super) async fn el_header(&self, number: u64) -> Result<Header, AbciError> {
        within("EL header read", self.opts.engine_timeout, self.engine.header_by_number(number))
            .await?
            .ok_or(AbciError::ElBlockMissing(number))
    }
}

/// Requires the request's representable fields to be exactly the ones the evidence determines.
fn check_request(
    req: &request::InitChain,
    expected: &GenesisExpectation,
    params: &ChainParams,
) -> Result<(), AbciError> {
    let l2_chain_id = params.l2_chain_id;
    if req.time != expected.genesis_time {
        return Err(AbciError::GenesisTimeMismatch {
            got: req.time,
            expected: expected.genesis_time,
        });
    }
    if req.consensus_params != GenesisConsensusParams::abci() {
        return Err(AbciError::GenesisConsensusParamsMismatch);
    }
    if req.chain_id != expected.chain_id {
        return Err(
            RuleViolation::InvalidChainId { chain_id: req.chain_id.clone(), l2_chain_id }.into()
        );
    }
    let initial_height = req.initial_height.value();
    if initial_height != expected.initial_height {
        return Err(AbciError::InitialHeight {
            got: initial_height,
            expected: expected.initial_height,
        });
    }
    check_validators(&req.validators, &expected.validators)
}

/// Requires the genesis validators to be exactly `expected`, in any order, without duplicates.
fn check_validators(
    validators: &[crate::wire::ValidatorUpdate],
    expected: &[(ConsensusKey, u64)],
) -> Result<(), AbciError> {
    let mismatch = AbciError::GenesisValidatorsMismatch;
    let mut genesis = std::collections::BTreeMap::new();
    for v in validators {
        let pubkey = v.pub_key;
        if genesis.insert(pubkey, v.power.value()).is_some() {
            return Err(mismatch(format!("validator {pubkey} is listed twice")));
        }
    }
    for (key, expected) in expected {
        match genesis.remove(key) {
            Some(power) if power == *expected => {}
            Some(power) => {
                return Err(mismatch(format!(
                    "validator {key} has power {power}, the generation key list gives \
                     {expected}"
                )));
            }
            None => return Err(mismatch(format!("generation key {key} is missing"))),
        }
    }
    match genesis.keys().next() {
        Some(extra) => {
            Err(mismatch(format!("validator {extra} is not in the generation key list")))
        }
        None => Ok(()),
    }
}

/// Requires a recovery generation's genesis validators to be exactly `keys`, each at power 1.
pub(crate) fn check_fallback_validators(
    validators: &[crate::wire::ValidatorUpdate],
    keys: &FallbackKeys,
) -> Result<(), AbciError> {
    let mismatch = AbciError::GenesisValidatorsMismatch;
    let mut listed = Vec::with_capacity(validators.len());
    for v in validators {
        if v.power.value() != 1 {
            return Err(mismatch(format!(
                "validator {} has power {}, a fallback key has power 1",
                v.pub_key,
                v.power.value()
            )));
        }
        listed.push(v.pub_key);
    }
    listed.sort();
    if let Some(pair) = listed.windows(2).find(|pair| pair[0] == pair[1]) {
        return Err(mismatch(format!("validator {} is listed twice", pair[0])));
    }
    if let Some(missing) = keys.keys().iter().find(|key| listed.binary_search(key).is_err()) {
        return Err(mismatch(format!(
            "fallback key {missing} of the generation key list {} is missing",
            keys.hash()
        )));
    }
    if let Some(extra) = listed.iter().find(|key| keys.keys().binary_search(key).is_err()) {
        return Err(mismatch(format!(
            "validator {extra} is not in the generation key list {}",
            keys.hash()
        )));
    }
    Ok(())
}

/// Maps an initial set CometBFT could not build to a validator mismatch.
fn not_a_validator_set(error: GenesisError) -> AbciError {
    match error {
        GenesisError::ValidatorSet(error) => {
            AbciError::GenesisValidatorsMismatch(format!("not a CometBFT validator set: {error}"))
        }
        other => other.into(),
    }
}
