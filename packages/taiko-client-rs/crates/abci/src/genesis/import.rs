//! Pure bootstrap verification shared by `InitChain` and state sync.

use alloy_primitives::{Address, B256};
use tendermint::Time;

use super::{
    AppStateJson, BootstrapWitness, GenesisConsensusParams, GenesisDoc, GenesisError,
    GenesisValidator, decode_bootstrap_state, genesis_time, verify_context,
};
use crate::{
    AnchorState, ChainParams, GenesisRecord, RawL1Header,
    fallback::FallbackKeys,
    key::ConsensusKey,
    recovery::{RecoveryError, RecoveryStart, VerifiedRecovery, recovery_anchor, verify_recovery},
    rules::chain_id_for,
    store::{AppState, STATE_SCHEMA_VERSION, Signers},
    types::ParentInfo,
    valstate::ValState,
};

/// Pure bootstrap facts; callers must independently check every retained header against own L1.
#[derive(Debug)]
pub struct VerifiedGenesis {
    /// Immutable deployment configuration.
    pub genesis: GenesisRecord,
    /// Initialization or recovery R anchor used as the new generation's floor.
    pub anchor: AnchorState,
    /// The generation key list; the evidence proves only its hash.
    pub fallback_keys: FallbackKeys,
    /// Fixed recovery start; never a moving latest checkpoint.
    pub recovery: Option<RecoveryStart>,
    /// The maximum anchor age in seconds for this generation.
    pub max_anchor_age: u64,
    /// The Inbox proxy the witness proves (`params.inbox`).
    pub inbox: Address,
    /// Headers whose own-L1 canonicality/finality must be checked before installing state.
    pub l1_headers: Vec<RawL1Header>,
}

/// The CometBFT genesis fields the bootstrap evidence and the generation keys determine.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GenesisExpectation {
    /// The 48-byte chain id of the generation.
    pub chain_id: String,
    /// The first consensus height: the generation's start height (S or c) plus one.
    pub initial_height: u64,
    /// The timestamp of `L1_0`, or of R for a recovery generation.
    pub genesis_time: Time,
    /// The generation keys in list order, each at voting power 1.
    pub validators: Vec<(ConsensusKey, u64)>,
}

/// Verifies bootstrap evidence without I/O and binds `fallback_keys` to its generation record.
///
/// Grants no finality: callers authenticate `l1_headers` against their own L1 before
/// [`VerifiedGenesis::start_state`].
pub fn verify_bootstrap(
    witness: &BootstrapWitness,
    params: &ChainParams,
    fallback_keys: FallbackKeys,
) -> Result<(VerifiedGenesis, GenesisExpectation), GenesisError> {
    let chain_id = |generation| {
        chain_id_for(params, generation)
            .map_err(|e| GenesisError::UnsupportedRecovery(e.to_string()))
    };
    let (verified, generation, genesis_time) = match witness {
        BootstrapWitness::Initial(w) => {
            let context = verify_context(&w.l1_header, &w.inbox, params)?;
            check_generation_key_list(&fallback_keys, context.fallback_keys_hash)?;
            let verified = VerifiedGenesis {
                genesis: context.genesis,
                anchor: context.anchor,
                fallback_keys,
                recovery: None,
                max_anchor_age: context.max_anchor_age,
                inbox: params.inbox,
                l1_headers: vec![w.l1_header.clone()],
            };
            (verified, 0, genesis_time(w.l1_header.timestamp())?)
        }
        BootstrapWitness::Recovery(w) => {
            let VerifiedRecovery { recovery, context, .. } = verify_recovery(w, params)?;
            if w.finalized_header != w.recovery_header || w.finalized_inbox != w.recovery_inbox {
                return Err(RecoveryError::Invalid(
                    "recovery genesis must embed the canonical R observation".into(),
                )
                .into());
            }
            check_generation_key_list(&fallback_keys, recovery.fallback_keys_hash)?;
            let anchor = recovery_anchor(w, params)?;
            let generation = recovery.generation;
            let time = genesis_time(recovery.l1_timestamp)?;
            let verified = VerifiedGenesis {
                genesis: context.genesis,
                anchor,
                fallback_keys,
                max_anchor_age: recovery.max_anchor_age,
                recovery: Some(recovery),
                inbox: params.inbox,
                l1_headers: vec![w.genesis.l1_header.clone(), w.recovery_header.clone()],
            };
            (verified, generation, time)
        }
    };
    let expected = GenesisExpectation {
        chain_id: chain_id(generation)?,
        initial_height: verified.start_height() + 1,
        genesis_time,
        validators: verified.initial_set(),
    };
    Ok((verified, expected))
}

/// Requires `keys` to be the list whose hash a generation record holds, `expected`.
fn check_generation_key_list(keys: &FallbackKeys, expected: B256) -> Result<(), GenesisError> {
    if keys.hash() != expected {
        return Err(GenesisError::FallbackKeysMismatch { got: keys.hash(), expected });
    }
    Ok(())
}

impl VerifiedGenesis {
    /// The generation's start height: S at generation zero, c for a recovery.
    pub fn start_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |recovery| recovery.height)
    }

    /// The EL hash at the generation's start: the Etna start hash, or ELHash(c) for a recovery.
    pub fn start_hash(&self) -> B256 {
        self.recovery.as_ref().map_or(self.genesis.genesis_hash, |recovery| recovery.el_hash)
    }

    /// The set that signs the generation's first two blocks.
    pub fn initial_set(&self) -> Vec<(ConsensusKey, u64)> {
        self.fallback_keys.validator_set()
    }

    /// The `AppState` the generation starts from, for `InitChain` and state sync alike. `parent`
    /// must be authenticated against [`VerifiedGenesis::start_hash`]; `anchor` is the one the
    /// start block inherited, never R.
    pub fn start_state(
        &self,
        chain_id: String,
        parent: ParentInfo,
        anchor: AnchorState,
    ) -> Result<AppState, GenesisError> {
        let height = self.start_height();
        Ok(AppState {
            schema_version: STATE_SCHEMA_VERSION,
            app_version: crate::app::APP_VERSION,
            chain_id,
            generation: self.recovery.as_ref().map_or(0, |recovery| recovery.generation),
            recovery: self.recovery.clone(),
            inbox: self.inbox,
            genesis: self.genesis.clone(),
            max_anchor_age: self.max_anchor_age,
            last_height: height,
            last_comet_hash: B256::ZERO,
            parent,
            anchor,
            val_state: ValState::genesis(height, &self.initial_set())?,
            parent_signers: Vec::new(),
            signers: Signers::start(&self.fallback_keys),
            fallback_keys: [(self.fallback_keys.hash(), self.fallback_keys.clone())].into(),
            execution_floor: None,
            snapshot_checkpoints: Vec::new(),
        })
    }
}

/// The fallback key list of the genesis validators' keys, sorted; `None` if not a valid list.
pub(crate) fn named_fallback_keys(
    keys: impl IntoIterator<Item = ConsensusKey>,
) -> Option<FallbackKeys> {
    let mut keys: Vec<_> = keys.into_iter().collect();
    keys.sort();
    FallbackKeys::new(keys).ok()
}

/// Rebuilds the original genesis document from its witness and requires `doc` to equal it.
/// No I/O and no finality; callers authenticate `l1_headers`.
pub fn verify_original_genesis(
    doc: &GenesisDoc,
    params: &ChainParams,
) -> Result<VerifiedGenesis, GenesisError> {
    let encoded = serde_json::to_vec(&doc.app_state).expect("genesis app state serializes");
    let witness = decode_bootstrap_state(&encoded)?;
    let keys = named_fallback_keys(doc.validators.iter().map(|validator| validator.pub_key.0))
        .ok_or_else(|| {
            GenesisError::UnsupportedRecovery(
                "genesis validators are not a fallback key list".into(),
            )
        })?;
    let (verified, expected) = verify_bootstrap(&witness, params, keys)?;
    if *doc != original_genesis_doc(&witness, &verified, &expected)? {
        return Err(GenesisError::UnsupportedRecovery(
            "genesis document differs from authenticated original identity".into(),
        ));
    }
    Ok(verified)
}

/// The original genesis document of `witness`, from what [`verify_bootstrap`] returns for it.
pub(crate) fn original_genesis_doc(
    witness: &BootstrapWitness,
    verified: &VerifiedGenesis,
    expected: &GenesisExpectation,
) -> Result<GenesisDoc, GenesisError> {
    Ok(GenesisDoc {
        genesis_time: expected.genesis_time.to_rfc3339(),
        chain_id: expected.chain_id.clone(),
        initial_height: expected.initial_height.to_string(),
        consensus_params: GenesisConsensusParams::etna(),
        validators: expected
            .validators
            .iter()
            .map(|(key, power)| GenesisValidator::new(*key, *power))
            .collect(),
        app_hash: super::genesis_app_hash(
            verified.start_height(),
            verified.start_hash(),
            &expected.validators,
        )?,
        app_state: match witness {
            BootstrapWitness::Initial(w) => AppStateJson::from(w),
            BootstrapWitness::Recovery(w) => AppStateJson::from(w),
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn original_identity_cannot_be_rebased_to_checkpoint() {
        let fx = crate::test_utils::Fixture::genesis(1);
        let mut doc = super::super::GenesisDoc::assemble(
            &fx.witness,
            fx.request.chain_id.clone(),
            &fx.fallback_keys.validator_set(),
        )
        .unwrap();
        doc.initial_height = "7".into();
        assert!(verify_original_genesis(&doc, &fx.params).is_err());
    }

    /// `InitChain` and state sync derive the same start state.
    #[tokio::test]
    async fn init_chain_and_state_sync_build_the_same_start_state() {
        use crate::{
            app::{App, AppOptions},
            recovery::recovery_parent,
            store::Store,
            test_utils::{init_chain_request, recovery_fixture},
            types::ParentInfo,
            wire::Request,
        };
        let fx = crate::test_utils::Fixture::genesis(3);
        let doc = GenesisDoc::assemble(
            &fx.witness,
            fx.request.chain_id.clone(),
            &fx.fallback_keys.validator_set(),
        )
        .unwrap();
        assert_eq!(init_chain_request(&doc), fx.request);
        let dir = tempfile::tempdir().unwrap();
        let mut app = fx.app(dir.path());
        app.handle(Request::InitChain(fx.request.clone())).await.unwrap();
        let fixed = verify_original_genesis(&doc, &fx.params).unwrap();
        let b_star = &fx.el_chain[0];
        let parent = ParentInfo {
            number: b_star.number,
            hash: b_star.hash_slow(),
            timestamp: b_star.timestamp,
            gas_limit: b_star.gas_limit,
            gas_used: b_star.gas_used,
            base_fee: b_star.base_fee_per_gas.unwrap(),
            difficulty: b_star.difficulty,
            grandparent_timestamp: 0,
        };
        let state = fixed.start_state(doc.chain_id.clone(), parent, fixed.anchor.clone()).unwrap();
        assert_eq!(app.state(), Some(&state));
        assert_eq!(state, fx.expected_state());
        assert_eq!(state.chain_context().max_anchor_age, fx.max_anchor_age);

        for c in [0, 6] {
            let (fx, l1, engine, _) = recovery_fixture(1, c, 1);
            let doc = crate::build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap().doc;
            let dir = tempfile::tempdir().unwrap();
            let store = Store::volatile(dir.path().to_path_buf());
            let mut app =
                App::new(l1, engine, fx.params.clone(), store.clone(), AppOptions::default())
                    .unwrap();
            app.handle(Request::InitChain(init_chain_request(&doc))).await.unwrap();
            let fixed = verify_original_genesis(&doc, &fx.params).unwrap();
            let history =
                store.load_recovery_bootstrap().unwrap().unwrap().verify(&fx.params).unwrap();
            assert_ne!(history.anchor, fixed.anchor, "c = {c}: the historical anchor is not R");
            let state = fixed
                .start_state(
                    doc.chain_id.clone(),
                    recovery_parent(&history.witness),
                    history.anchor,
                )
                .unwrap();
            assert_eq!(app.state(), Some(&state), "c = {c}");
            assert_eq!(state.last_height, c);
            assert_eq!(
                state.chain_context().max_anchor_age,
                crate::test_utils::RECOVERY_MAX_ANCHOR_AGE
            );
            assert_ne!(state.max_anchor_age, fx.max_anchor_age);
        }
    }

    #[tokio::test]
    async fn an_out_of_bounds_generation_zero_record_refuses_only_generation_zero() {
        use crate::{
            app::{App, AppOptions},
            genesis::GenesisError,
            l1::WitnessError,
            store::Store,
            test_utils::{
                GenesisSpec, RECOVERY_MAX_ANCHOR_AGE, init_chain_request, recovery_fixture_over,
            },
            wire::Request,
        };
        for max_anchor_age in [0, 1_151] {
            let spec = GenesisSpec { max_anchor_age, ..GenesisSpec::new(2) };
            let base = crate::test_utils::Fixture::build(spec.clone());
            let refused = |result: Result<_, GenesisError>| {
                matches!(
                    result,
                    Err(GenesisError::Witness(error)) if *error == WitnessError::InvalidMaxAnchorAge(max_anchor_age)
                )
            };
            assert!(refused(
                verify_bootstrap(
                    &BootstrapWitness::Initial(base.witness.clone()),
                    &base.params,
                    base.fallback_keys.clone(),
                )
                .map(|_| ())
            ));
            let doc = GenesisDoc::assemble(
                &base.witness,
                base.request.chain_id.clone(),
                &base.fallback_keys.validator_set(),
            )
            .unwrap();
            assert!(refused(verify_original_genesis(&doc, &base.params).map(|_| ())));
            let dir = tempfile::tempdir().unwrap();
            let mut app = base.app(dir.path());
            assert!(app.handle(Request::InitChain(base.request.clone())).await.is_err());
            assert!(app.state().is_none());

            let (fx, l1, engine, witness) = recovery_fixture_over(spec, 1, 6, 1, 100);
            let recovery = crate::recovery::verify_recovery_witness(&witness, &fx.params).unwrap();
            assert_eq!(recovery.max_anchor_age, RECOVERY_MAX_ANCHOR_AGE);
            let doc = crate::build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap().doc;
            let fixed = verify_original_genesis(&doc, &fx.params).unwrap();
            assert_eq!(fixed.max_anchor_age, RECOVERY_MAX_ANCHOR_AGE);
            let dir = tempfile::tempdir().unwrap();
            let store = Store::volatile(dir.path().to_path_buf());
            let mut app =
                App::new(l1, engine, fx.params.clone(), store, AppOptions::default()).unwrap();
            app.handle(Request::InitChain(init_chain_request(&doc))).await.unwrap();
            assert_eq!(app.state().unwrap().max_anchor_age, RECOVERY_MAX_ANCHOR_AGE);
        }
    }
}
