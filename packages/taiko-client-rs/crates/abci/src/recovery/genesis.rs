//! Unique recovery genesis, independent of a node's moving admission checkpoint.
use super::{
    RecoveryError, RecoveryStart, RecoveryWitness, VerifiedRecovery, authenticate_recovery,
    verify::invalid, verify_recovery,
};
use crate::{
    ChainParams, GenesisDoc, L1Source,
    engine::ExecutionHistory,
    fallback::{FallbackKeys, fetch_fallback_keys},
    genesis::{AppStateJson, GenesisConsensusParams, GenesisValidator, genesis_time},
    l1::{OwnFinality, layout::inbox, own_finality},
    rules::chain_id_for,
};

/// The one [`RecoveryBootstrap`] sidecar schema; any other is refused.
pub const RECOVERY_BOOTSTRAP_VERSION: u32 = 3;

impl RecoveryWitness {
    /// Pin the genesis observation to R so later finalized checkpoints cannot change it.
    pub fn at_recovery(&self) -> Self {
        Self {
            finalized_header: self.recovery_header.clone(),
            finalized_inbox: self.recovery_inbox.clone(),
            ..self.clone()
        }
    }
}

/// Fixed recovery genesis and the own-L1 evidence used to build it.
pub struct RecoveryGenesis {
    /// Comet genesis with the observation pinned to R.
    pub doc: GenesisDoc,
    /// Original finalized observation for the operator's plan.
    pub witness: RecoveryWitness,
    /// Authenticated generation boundary.
    pub recovery: RecoveryStart,
}

/// Authenticates the requested generation and builds its fixed genesis.
pub async fn build_recovery_genesis<L: L1Source + ?Sized, E: ExecutionHistory + ?Sized>(
    l1: &L,
    engine: &E,
    params: &ChainParams,
    generation: u64,
) -> Result<RecoveryGenesis, RecoveryError> {
    let witness = authenticate_recovery(l1, engine, params, generation).await?;
    let fixed = witness.at_recovery();
    let (_, VerifiedBootstrap { recovery, fallback_keys, .. }) =
        recovery_bootstrap(l1, params, &fixed).await?;
    let doc = GenesisDoc {
        genesis_time: genesis_time(recovery.l1_timestamp).map_err(invalid)?.to_rfc3339(),
        chain_id: chain_id_for(params, generation).map_err(invalid)?,
        initial_height: (recovery.height + 1).to_string(),
        consensus_params: GenesisConsensusParams::etna(),
        validators: fallback_keys.keys().iter().map(|key| GenesisValidator::new(*key, 1)).collect(),
        app_hash: crate::genesis::genesis_app_hash(
            recovery.height,
            recovery.el_hash,
            &fallback_keys.validator_set(),
        )
        .map_err(invalid)?,
        app_state: AppStateJson::from(&fixed),
    };
    Ok(RecoveryGenesis { doc, witness, recovery })
}

/// Immutable local evidence retained before publishing recovery state; never a trust grant.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryBootstrap {
    /// Sidecar schema; only [`RECOVERY_BOOTSTRAP_VERSION`] is supported.
    pub(crate) version: u32,
    /// Canonical R-observation witness RLP, without the JSON wrapper or discriminator.
    pub(crate) witness: alloy_primitives::Bytes,
    /// Historical anchor RLP, absent only for the explicit c=S genesis context.
    pub(crate) anchor: Option<alloy_primitives::Bytes>,
    /// The generation key list, kept so a restart need not fetch it again.
    pub(crate) fallback_keys: FallbackKeys,
}

/// What [`RecoveryBootstrap::verify`] authenticates from a retained sidecar.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VerifiedBootstrap {
    /// The canonical R-observation witness the sidecar retains.
    pub witness: super::RecoveryWitness,
    /// The anchor the start EL block c inherited (the deployment anchor at c = S); never R.
    pub anchor: crate::types::AnchorState,
    /// The fixed recovery start of `witness`.
    pub recovery: super::RecoveryStart,
    /// The immutable deployment genesis record proven at `L1_0`.
    pub genesis: crate::types::GenesisRecord,
    /// The generation key list, which signs c + 1 and c + 2.
    pub fallback_keys: FallbackKeys,
}

impl RecoveryBootstrap {
    /// Authenticates the stored proofs, their linkage to the start header and the key list.
    pub fn verify(&self, params: &ChainParams) -> Result<VerifiedBootstrap, RecoveryError> {
        use alloy_rlp::Decodable;
        if self.version != RECOVERY_BOOTSTRAP_VERSION {
            return Err(invalid("unsupported recovery bootstrap sidecar"));
        }
        let mut bytes = self.witness.as_ref();
        let witness = super::RecoveryWitness::decode(&mut bytes).map_err(invalid)?;
        if !bytes.is_empty() ||
            witness.finalized_header != witness.recovery_header ||
            witness.finalized_inbox != witness.recovery_inbox
        {
            return Err(invalid("bootstrap witness is not the canonical R observation"));
        }
        let VerifiedRecovery { recovery, context, landing_generation } =
            verify_recovery(&witness, params)?;
        if self.fallback_keys.hash() != recovery.fallback_keys_hash {
            return Err(invalid(format!(
                "bootstrap fallback key list hashes to {}, the generation record holds {}",
                self.fallback_keys.hash(),
                recovery.fallback_keys_hash
            )));
        }
        let anchor = match (&self.anchor, recovery.height) {
            (None, height) if height == context.genesis.genesis_height => context.anchor,
            (Some(bytes), height) if height > context.genesis.genesis_height => {
                let mut bytes = bytes.as_ref();
                let evidence = crate::AnchorWitness::decode(&mut bytes).map_err(invalid)?;
                if !bytes.is_empty() {
                    return Err(invalid("trailing historical anchor bytes"));
                }
                let anchor =
                    crate::l1::verify_anchor_witness(&evidence, params.inbox).map_err(invalid)?;
                let crate::rules::ExtraDataPrefix {
                    generation: old_generation,
                    anchor: number,
                    ..
                } = crate::rules::decode_extra_data_prefix(&witness.el_header.extra_data)
                    .map_err(invalid)?;
                if old_generation != landing_generation ||
                    anchor.inbox.recovery_generation != old_generation ||
                    anchor.number != number ||
                    anchor.number < context.genesis.l1_0 ||
                    anchor.number > recovery.l1_number ||
                    witness.el_header.parent_beacon_block_root != Some(anchor.state_root)
                {
                    return Err(invalid(format!(
                        "historical c anchor contradicts authenticated EL header/landing: header generation={old_generation}, landing generation={landing_generation}, anchor generation={}, number={number}/{}, L1_0={}, R={}, root={:?}/{}",
                        anchor.inbox.recovery_generation,
                        anchor.number,
                        context.genesis.l1_0,
                        recovery.l1_number,
                        witness.el_header.parent_beacon_block_root,
                        anchor.state_root
                    )));
                }
                anchor
            }
            _ => return Err(invalid("historical anchor presence contradicts start height")),
        };
        Ok(VerifiedBootstrap {
            witness,
            anchor,
            recovery,
            genesis: context.genesis,
            fallback_keys: self.fallback_keys.clone(),
        })
    }
}

/// Authenticates R's anchor facts from the recovery witness's R observation.
pub(crate) fn recovery_anchor(
    witness: &super::RecoveryWitness,
    params: &ChainParams,
) -> Result<crate::AnchorState, RecoveryError> {
    let proofs = &witness.recovery_inbox.storage;
    crate::l1::verify_anchor_witness(
        &crate::AnchorWitness {
            l1_header: witness.recovery_header.clone(),
            inbox: crate::AccountWitness {
                storage: crate::l1::layout::inbox::anchor_slots()
                    .iter()
                    .filter_map(|slot| proofs.iter().find(|p| p.slot == *slot))
                    .cloned()
                    .collect(),
                ..witness.recovery_inbox.clone()
            },
        },
        params.inbox,
    )
    .map_err(invalid)
}

/// Fetches c's historical anchor and the generation keys, and returns the verified sidecar.
pub(crate) async fn recovery_bootstrap<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    witness: &super::RecoveryWitness,
) -> Result<(RecoveryBootstrap, VerifiedBootstrap), RecoveryError> {
    let anchor = historical_anchor(l1, params, witness).await?;
    let fallback_keys = generation_keys(l1, params, witness).await?;
    bootstrap_from(params, witness, anchor, fallback_keys)
}

/// The anchor witness RLP of the historical anchor c inherited, final and canonical in the own
/// L1, or `None` at c = S.
pub(crate) async fn historical_anchor<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    witness: &super::RecoveryWitness,
) -> Result<Option<alloy_primitives::Bytes>, RecoveryError> {
    let start = crate::l1::witness::claimed_start_height(&witness.genesis.inbox)
        .ok_or_else(|| invalid("missing deployment start slot"))?;
    let anchor = if witness.el_header.number == start {
        None
    } else {
        let number = crate::rules::decode_extra_data_prefix(&witness.el_header.extra_data)
            .map_err(invalid)?
            .anchor;
        let header = crate::l1::header_at(l1, number).await?;
        match own_finality(l1, number, header.hash()).await? {
            OwnFinality::Canonical => {}
            OwnFinality::NotFinal { .. } => {
                return Err(RecoveryError::Unavailable("historical c anchor is not final".into()));
            }
            OwnFinality::OffChain { .. } => {
                return Err(invalid("historical c anchor is not canonical"));
            }
        }
        let inbox = l1.account_witness(params.inbox, &inbox::anchor_slots(), number).await?;
        Some(alloy_rlp::encode(crate::AnchorWitness { l1_header: header, inbox }).into())
    };
    Ok(anchor)
}

/// The generation key list, fetched by hash at R; failures are unavailable input. Old lists
/// may need many log queries, so callers bound each read, not the whole acquisition.
pub(crate) async fn generation_keys<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    witness: &super::RecoveryWitness,
) -> Result<FallbackKeys, RecoveryError> {
    // Discovery only: `bootstrap_from` authenticates this word.
    let hash_slot = inbox::generation_slots(witness.generation)[3];
    let hash = witness
        .recovery_inbox
        .storage
        .iter()
        .find(|proof| proof.slot == hash_slot)
        .map(|proof| alloy_primitives::B256::from(proof.value))
        .ok_or_else(|| invalid("missing generation record fallbackKeysHash slot"))?;
    let r = &witness.recovery_header;
    fetch_fallback_keys(l1, params.inbox, hash, r.hash(), r.number(), 0)
        .await
        .map_err(|error| RecoveryError::Unavailable(error.to_string()))
}

/// The sidecar of `witness`, `anchor` and `fallback_keys`, and what it authenticates.
pub(crate) fn bootstrap_from(
    params: &ChainParams,
    witness: &super::RecoveryWitness,
    anchor: Option<alloy_primitives::Bytes>,
    fallback_keys: FallbackKeys,
) -> Result<(RecoveryBootstrap, VerifiedBootstrap), RecoveryError> {
    let bootstrap = RecoveryBootstrap {
        version: RECOVERY_BOOTSTRAP_VERSION,
        witness: alloy_rlp::encode(witness).into(),
        anchor,
        fallback_keys,
    };
    let verified = bootstrap.verify(params)?;
    Ok((bootstrap, verified))
}

/// Reconstructs the parent summary exclusively from the authenticated start and its parent.
pub fn recovery_parent(w: &super::RecoveryWitness) -> crate::types::ParentInfo {
    let header = &w.el_header;
    crate::types::ParentInfo {
        number: header.number,
        hash: header.hash_slow(),
        timestamp: header.timestamp,
        gas_limit: header.gas_limit,
        gas_used: header.gas_used,
        base_fee: header.base_fee_per_gas.unwrap_or(0),
        difficulty: header.difficulty,
        grandparent_timestamp: w.parent_headers.first().map_or(0, |parent| parent.timestamp),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        L1Error,
        fallback::FALLBACK_KEYS_UPDATED,
        genesis::verify_deployment_context,
        recovery::verify_recovery_witness,
        test_utils::{
            L1Call, fallback_list, recovery_fallback_keys, recovery_fixture, serve_fallback_keys,
        },
    };

    #[tokio::test]
    async fn bootstrap_verify_returns_start_and_genesis() {
        for c in [0, 6] {
            let (fx, l1, _, w) = recovery_fixture(1, c, 1);
            let w = w.at_recovery();
            let (sidecar, fetched) = recovery_bootstrap(&l1, &fx.params, &w).await.unwrap();
            let verified = sidecar.verify(&fx.params).unwrap();
            assert_eq!(verified, fetched, "c = {c}");
            assert_eq!(verified.witness, w);
            assert_eq!(verified.recovery, verify_recovery_witness(&w, &fx.params).unwrap());
            let context =
                verify_deployment_context(&w.genesis.l1_header, &w.genesis.inbox, &fx.params)
                    .unwrap();
            assert_eq!(verified.genesis, context.genesis);
            assert_eq!(verified.genesis, fx.genesis);
            if c == 0 {
                assert_eq!(verified.anchor, context.anchor);
            } else {
                assert_eq!(verified.anchor, fx.anchor_state(&l1, fx.genesis.l1_0));
            }
        }
    }

    /// A later ruleset may change `extraData` after its 13-byte prefix.
    #[tokio::test]
    async fn bootstrap_reads_only_the_prefix_of_the_retained_header_extra_data() {
        use crate::test_utils::{GenesisSpec, recovery_fixture_editing};
        for len in [13, 30] {
            let (fx, l1, engine, w) =
                recovery_fixture_editing(GenesisSpec::new(2), 1, 6, 1, 100, |el| {
                    let mut extra = el.extra_data.to_vec();
                    extra.resize(len, 0xab);
                    el.extra_data = extra.into();
                });
            assert_eq!(w.el_header.extra_data.len(), len);
            let (sidecar, fetched) =
                recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await.unwrap();
            assert_eq!(sidecar.verify(&fx.params).unwrap(), fetched, "{len} bytes");
            assert_eq!(fetched.anchor, fx.anchor_state(&l1, fx.genesis.l1_0), "{len} bytes");
            crate::build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap();
        }
        let (fx, l1, _, w) = recovery_fixture_editing(GenesisSpec::new(2), 1, 6, 1, 100, |el| {
            el.extra_data = el.extra_data.slice(..12);
        });
        assert!(matches!(
            recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await,
            Err(RecoveryError::Invalid(_))
        ));
    }

    #[tokio::test]
    async fn recovery_genesis_validators_are_the_generation_keys_at_power_one() {
        let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
        let keys = recovery_fallback_keys();
        let (sidecar, verified) =
            recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await.unwrap();
        assert_eq!(sidecar.version, RECOVERY_BOOTSTRAP_VERSION);
        assert_eq!(sidecar.fallback_keys, keys);
        assert_eq!(verified.fallback_keys, keys);
        let r = w.recovery_header.hash();
        let read_at_r = l1.calls().iter().any(|call| {
            matches!(call, L1Call::CallAt { address, hash, .. }
                if *address == fx.params.inbox && *hash == r)
        });
        assert!(read_at_r, "the list is read at R");
        let doc = build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap().doc;
        let validators: Vec<_> =
            doc.validators.iter().map(|v| (v.pub_key.0, v.power.as_str())).collect();
        assert_eq!(validators, keys.keys().iter().map(|key| (*key, "1")).collect::<Vec<_>>());
        assert_eq!(
            doc.app_hash,
            crate::genesis::genesis_app_hash(6, w.el_header.hash_slow(), &keys.validator_set())
                .unwrap()
        );
    }

    /// After a later `setFallbackKeys`, the list comes from its `FallbackKeysUpdated` log.
    #[tokio::test]
    async fn bootstrap_finds_a_list_replaced_at_r_by_its_logs() {
        let (fx, l1, _, w) = recovery_fixture(1, 6, 1);
        let keys = recovery_fallback_keys();
        serve_fallback_keys(&l1, fx.params.inbox, &fallback_list(&[5]));
        l1.insert_log(
            90,
            fx.params.inbox,
            [FALLBACK_KEYS_UPDATED, keys.hash()],
            keys.abi_encode().into(),
        );
        let (sidecar, _) = recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await.unwrap();
        assert_eq!(sidecar.fallback_keys, keys);
    }

    #[tokio::test]
    async fn unavailable_generation_key_list_leaves_the_bootstrap_unavailable() {
        let (fx, l1, _, w) = recovery_fixture(1, 6, 1);
        l1.state().call_fail = Some(L1Error::Rpc("pruned".into()));
        assert!(matches!(
            recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await,
            Err(RecoveryError::Unavailable(_))
        ));
        l1.state().log_fail = Some(L1Error::Rpc("log range".into()));
        assert!(matches!(
            recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await,
            Err(RecoveryError::Unavailable(_))
        ));
    }

    #[tokio::test]
    async fn bootstrap_refuses_another_version_or_list() {
        let (fx, l1, _, w) = recovery_fixture(1, 6, 1);
        let (sidecar, _) = recovery_bootstrap(&l1, &fx.params, &w.at_recovery()).await.unwrap();
        assert_eq!(RECOVERY_BOOTSTRAP_VERSION, 3);
        for version in [1, 2, RECOVERY_BOOTSTRAP_VERSION + 1] {
            let old = RecoveryBootstrap { version, ..sidecar.clone() };
            assert!(matches!(old.verify(&fx.params), Err(RecoveryError::Invalid(_))), "{version}");
        }
        let other = RecoveryBootstrap { fallback_keys: fallback_list(&[1]), ..sidecar };
        assert!(matches!(
            other.verify(&fx.params),
            Err(RecoveryError::Invalid(message)) if message.contains("hashes to")
        ));
    }
}
