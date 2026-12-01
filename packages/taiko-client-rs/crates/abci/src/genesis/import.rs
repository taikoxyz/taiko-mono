//! Pure bootstrap verification shared by `InitChain` and offline checkpoint import.

use alloy_primitives::{Address, B256};
use tendermint::Time;

use super::{
    AppStateJson, BootstrapWitness, GenesisConsensusParams, GenesisDoc, GenesisError,
    GenesisValidator, decode_bootstrap_state, genesis_time, verify_context,
};
use crate::{
    AnchorState, ChainParams, GenerationTiming, GenesisRecord, RawL1Header,
    fallback::FallbackKeys,
    key::ConsensusKey,
    recovery::{RecoveryError, RecoveryOrigin, VerifiedRecovery, recovery_anchor, verify_recovery},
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
    /// The fallback key list whose hash the generation's origin record holds: its keys sign the
    /// generation's first two blocks, each at power 1. The evidence proves only that hash; the
    /// list is the caller's, accepted only under it.
    pub fallback_keys: FallbackKeys,
    /// Fixed recovery origin; never a moving latest checkpoint.
    pub recovery: Option<RecoveryOrigin>,
    /// The forced inclusion delay and maximum anchor age of the generation's origin record:
    /// generation 0's, or the recovery origin's ([`RecoveryOrigin::timing`]).
    pub timing: GenerationTiming,
    /// The Inbox proxy the witness proves (`params.inbox`).
    pub inbox: Address,
    /// Headers whose own-L1 canonicality/finality must be checked before installing state.
    pub l1_headers: Vec<RawL1Header>,
}

/// The CometBFT genesis fields the bootstrap evidence and the origin fallback key list determine:
/// `InitChain` compares its request with them, and import the whole original document.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GenesisExpectation {
    /// The 48-byte chain id of the generation (appendix A).
    pub chain_id: String,
    /// The first consensus height: the generation's origin height (S or c) plus one.
    pub initial_height: u64,
    /// The timestamp of `L1_0`, or of R for a recovery generation.
    pub genesis_time: Time,
    /// The genesis validators: the keys of the origin fallback key list in list order, each at
    /// voting power 1.
    pub validators: Vec<(ConsensusKey, u64)>,
}

/// Verifies bootstrap evidence once, without I/O, and binds `fallback_keys` to it: generation
/// zero's Inbox witness at `L1_0`, whose origin record's fourth word must be the list's hash; or
/// a recovery witness (fixed origin, R observation and the deployment context, once) that embeds
/// R as its finalized observation, with R's anchor as the floor, whose origin record must hold
/// the list's hash. A list with another hash is [`GenesisError::FallbackKeysMismatch`]. Returns
/// the verified facts and the genesis fields they determine.
///
/// This grants no finality: callers authenticate `l1_headers` against their own L1 and acquire
/// the origin's EL parent (and a recovery's historical anchor) before
/// [`VerifiedGenesis::origin_state`].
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
            check_origin_list(&fallback_keys, context.fallback_keys_hash)?;
            let verified = VerifiedGenesis {
                genesis: context.genesis,
                anchor: context.anchor,
                fallback_keys,
                recovery: None,
                timing: context.timing,
                inbox: params.inbox,
                l1_headers: vec![w.l1_header.clone()],
            };
            (verified, 0, genesis_time(w.l1_header.timestamp())?)
        }
        BootstrapWitness::Recovery(w) => {
            let VerifiedRecovery { origin, context, .. } = verify_recovery(w, params)?;
            if w.finalized_header != w.recovery_header || w.finalized_inbox != w.recovery_inbox {
                return Err(RecoveryError::Invalid(
                    "recovery genesis must embed the canonical R observation".into(),
                )
                .into());
            }
            check_origin_list(&fallback_keys, origin.fallback_keys_hash)?;
            let anchor = recovery_anchor(w, params)?;
            let generation = origin.generation;
            let time = genesis_time(origin.l1_timestamp)?;
            let verified = VerifiedGenesis {
                genesis: context.genesis,
                anchor,
                fallback_keys,
                timing: origin.timing,
                recovery: Some(origin),
                inbox: params.inbox,
                l1_headers: vec![w.genesis.l1_header.clone(), w.recovery_header.clone()],
            };
            (verified, generation, time)
        }
    };
    let expected = GenesisExpectation {
        chain_id: chain_id(generation)?,
        initial_height: verified.origin_height() + 1,
        genesis_time,
        validators: verified.initial_set(),
    };
    Ok((verified, expected))
}

/// Requires `keys` to be the list whose hash an origin record holds, `expected`.
fn check_origin_list(keys: &FallbackKeys, expected: B256) -> Result<(), GenesisError> {
    if keys.hash() != expected {
        return Err(GenesisError::FallbackKeysMismatch { got: keys.hash(), expected });
    }
    Ok(())
}

impl VerifiedGenesis {
    /// The generation's origin height: S at generation zero, c for a recovery.
    pub fn origin_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |origin| origin.height)
    }

    /// The EL hash at the origin, which the genesis's `app_hash` commits with the genesis
    /// validator state (CONS-3.1-8): the start hash at generation zero, ELHash(c) for a recovery.
    pub fn origin_hash(&self) -> B256 {
        self.recovery.as_ref().map_or(self.genesis.genesis_hash, |origin| origin.el_hash)
    }

    /// The set that signs the generation's first two blocks, keys with their powers: the origin
    /// fallback keys in list order, each at power 1.
    pub fn initial_set(&self) -> Vec<(ConsensusKey, u64)> {
        self.fallback_keys.validator_set()
    }

    /// The `AppState` the generation starts from at its origin, for `InitChain` and import alike
    /// (START-10-22, RECOV-8.4-7..11, DATA-5.4-1): `parent` summarizes the origin EL block (the
    /// Etna start block or c), which the caller authenticated against
    /// [`VerifiedGenesis::origin_hash`]; `anchor` is the anchor that block inherited:
    /// [`VerifiedGenesis::anchor`] (`L1_0`) at generation zero, or a recovery's historical
    /// anchor from its verified bootstrap sidecar
    /// ([`VerifiedBootstrap::anchor`](crate::recovery::VerifiedBootstrap::anchor)), never R. The
    /// state holds the origin's forced inclusion cursor, CometBFT's genesis validator state of
    /// the initial set ([`VerifiedGenesis::initial_set`]) at the origin height, which fails
    /// exactly where CometBFT would refuse the set, no parent signers (the first block has no
    /// LastCommit), the fallback keys as the source of both sets the origin state holds, and the
    /// origin fallback key list in its cache of lists by hash.
    pub fn origin_state(
        &self,
        chain_id: String,
        parent: ParentInfo,
        anchor: AnchorState,
    ) -> Result<AppState, GenesisError> {
        let height = self.origin_height();
        Ok(AppState {
            schema_version: STATE_SCHEMA_VERSION,
            app_version: crate::app::APP_VERSION,
            chain_id,
            generation: self.recovery.as_ref().map_or(0, |origin| origin.generation),
            recovery: self.recovery.clone(),
            inbox: self.inbox,
            genesis: self.genesis.clone(),
            timing: self.timing,
            last_height: height,
            last_comet_hash: B256::ZERO,
            parent,
            anchor,
            forced_cursor: self.recovery.as_ref().map_or(0, |origin| origin.forced_cursor),
            val_state: ValState::genesis(height, &self.initial_set())?,
            // The generation's first block has no LastCommit.
            parent_signers: Vec::new(),
            // The origin keys sign the generation's first two blocks.
            signers: Signers::origin(&self.fallback_keys),
            fallback_keys: [(self.fallback_keys.hash(), self.fallback_keys.clone())].into(),
            execution_floor: None,
        })
    }
}

/// The fallback key list a set of genesis validators names: their keys, in ascending order.
/// Their powers and order are left to the comparison with what the list determines. `None` when
/// the keys do not form a list (none, more than 128, or one twice).
pub(crate) fn named_fallback_keys(
    keys: impl IntoIterator<Item = ConsensusKey>,
) -> Option<FallbackKeys> {
    let mut keys: Vec<_> = keys.into_iter().collect();
    keys.sort();
    FallbackKeys::new(keys).ok()
}

/// Reconstructs and compares the complete original stock genesis document from its witnesses:
/// [`verify_bootstrap`] and an exact comparison of every field with the expected document.
/// The document's validators name its origin fallback key list, which is accepted only when it
/// hashes to the origin record's `fallbackKeysHash`; the returned facts carry it.
/// This performs no I/O and grants no finality or authority; callers authenticate `l1_headers`.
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
    let expected = GenesisDoc {
        genesis_time: expected.genesis_time.to_rfc3339(),
        chain_id: expected.chain_id,
        initial_height: expected.initial_height.to_string(),
        consensus_params: GenesisConsensusParams::etna(),
        validators: expected
            .validators
            .iter()
            .map(|(key, power)| GenesisValidator::new(*key, *power))
            .collect(),
        app_hash: super::genesis_app_hash(
            verified.origin_height(),
            verified.origin_hash(),
            &expected.validators,
        )?,
        app_state: match &witness {
            BootstrapWitness::Initial(w) => AppStateJson::from(w),
            BootstrapWitness::Recovery(w) => AppStateJson::from(w),
        },
    };
    if *doc != expected {
        return Err(GenesisError::UnsupportedRecovery(
            "genesis document differs from authenticated original identity".into(),
        ));
    }
    Ok(verified)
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

    /// The import's origin `AppState` (`VerifiedGenesis::origin_state` over its verified
    /// original genesis) is exactly the state `InitChain` persists for the same genesis: at
    /// generation zero, and at a recovery origin c (c = 0 and c > 0), whose anchor is the
    /// historical one of its verified bootstrap sidecar, not R (DATA-5.4-1, RECOV-8.4-7), and
    /// whose forced inclusion delay and maximum anchor age are its own origin record's.
    #[tokio::test]
    async fn init_chain_and_import_build_the_same_origin_state() {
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
        // The import summarizes its origin header, the Etna start block, as the parent, with no
        // grandparent.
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
        let state = fixed.origin_state(doc.chain_id.clone(), parent, fixed.anchor.clone()).unwrap();
        assert_eq!(app.state(), Some(&state));
        assert_eq!(state, fx.expected_state());
        // Generation 0's blocks are checked with its origin record's fifth word.
        assert_eq!(state.chain_context().timing, fx.timing);

        for c in [0, 6] {
            let (fx, l1, engine, _) = recovery_fixture(1, c, 1);
            let doc = crate::build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap();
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
                .origin_state(
                    doc.chain_id.clone(),
                    recovery_parent(&history.witness),
                    history.anchor,
                )
                .unwrap();
            assert_eq!(app.state(), Some(&state), "c = {c}");
            assert_eq!(state.last_height, c);
            // The recovery generation's blocks are checked with its own origin record's fifth
            // word, which slot 282 held when `recover` wrote it, not generation 0's.
            assert_eq!(state.chain_context().timing, crate::test_utils::recovery_timing());
            assert_ne!(state.timing, fx.timing);
        }
    }

    /// The deployment bounds gate only the generation being started. A generation 0 record
    /// whose delay is 0 or whose maximum anchor age is below 1152 s, as a bad pre-start
    /// correction of slot 282 leaves it, refuses generation 0's genesis, InitChain and import;
    /// a recovery to generation 1, whose record holds the corrected word, still verifies, builds
    /// its genesis, runs InitChain and imports, because it never runs generation 0's values.
    #[tokio::test]
    async fn an_out_of_bounds_generation_zero_record_refuses_only_generation_zero() {
        use crate::{
            app::{App, AppOptions},
            genesis::GenesisError,
            l1::WitnessError,
            store::Store,
            test_utils::{GenesisSpec, init_chain_request, recovery_fixture_over, recovery_timing},
            wire::Request,
        };
        for (forced_inclusion_delay, max_anchor_age) in [(0, 7_200), (3_600, 1_000)] {
            let spec =
                GenesisSpec { forced_inclusion_delay, max_anchor_age, ..GenesisSpec::new(2) };
            let base = crate::test_utils::Fixture::build(spec.clone());
            let refused = |result: Result<_, GenesisError>| {
                matches!(
                    result,
                    Err(GenesisError::Witness(error)) if *error == WitnessError::InvalidForcedInclusionConfig {
                        delay: forced_inclusion_delay,
                        max_anchor_age,
                    }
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
            let origin = crate::recovery::verify_recovery_witness(&witness, &fx.params).unwrap();
            assert_eq!(origin.timing, recovery_timing());
            let doc = crate::build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap();
            let fixed = verify_original_genesis(&doc, &fx.params).unwrap();
            assert_eq!(fixed.timing, recovery_timing());
            let dir = tempfile::tempdir().unwrap();
            let store = Store::volatile(dir.path().to_path_buf());
            let mut app =
                App::new(l1, engine, fx.params.clone(), store, AppOptions::default()).unwrap();
            app.handle(Request::InitChain(init_chain_request(&doc))).await.unwrap();
            assert_eq!(app.state().unwrap().timing, recovery_timing());
        }
    }
}
