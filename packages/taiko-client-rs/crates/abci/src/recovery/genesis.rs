//! Unique recovery genesis, independent of a node's moving admission checkpoint.
use super::{RecoveryError, RecoveryWitness, authenticate_recovery, verify::invalid};
use crate::{
    BootstrapWitness, ChainParams, GenesisDoc, L1Source,
    engine::Engine,
    fallback::{FallbackKeys, fetch_fallback_keys},
    genesis::{original_genesis_doc, verify_bootstrap},
    l1::layout::inbox,
};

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

/// Authenticates the requested generation and builds its fixed genesis, with the observation
/// pinned to R.
pub async fn build_recovery_genesis<L: L1Source + ?Sized, E: Engine + ?Sized>(
    l1: &L,
    engine: &E,
    params: &ChainParams,
    generation: u64,
) -> Result<GenesisDoc, RecoveryError> {
    let fixed = authenticate_recovery(l1, engine, params, generation).await?.at_recovery();
    let keys = generation_keys(l1, params, &fixed).await?;
    let witness = BootstrapWitness::Recovery(fixed);
    let (verified, expected) = verify_bootstrap(&witness, params, keys).map_err(invalid)?;
    original_genesis_doc(&witness, &verified, &expected).map_err(invalid)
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

/// The generation key list, fetched by hash at R; failures are unavailable input. Old lists
/// may need many log queries, so callers bound each read, not the whole acquisition.
pub(crate) async fn generation_keys<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    witness: &super::RecoveryWitness,
) -> Result<FallbackKeys, RecoveryError> {
    // Discovery only: `verify_bootstrap` authenticates this word.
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        L1Error,
        fallback::FALLBACK_KEYS_UPDATED,
        test_utils::{
            L1Call, fallback_list, recovery_fallback_keys, recovery_fixture, serve_fallback_keys,
        },
    };

    #[tokio::test]
    async fn recovery_genesis_validators_are_the_generation_keys_at_power_one() {
        let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
        let keys = recovery_fallback_keys();
        assert_eq!(generation_keys(&l1, &fx.params, &w).await.unwrap(), keys);
        let r = w.recovery_header.hash();
        let read_at_r = l1.calls().iter().any(|call| {
            matches!(call, L1Call::CallAt { address, hash, .. }
                if *address == fx.params.inbox && *hash == r)
        });
        assert!(read_at_r, "the list is read at R");
        let doc = build_recovery_genesis(&l1, &engine, &fx.params, 1).await.unwrap();
        let validators: Vec<_> =
            doc.validators.iter().map(|v| (v.pub_key.0, v.power.as_str())).collect();
        assert_eq!(validators, keys.keys().iter().map(|key| (*key, "1")).collect::<Vec<_>>());
        assert_eq!(doc.app_hash, crate::genesis::genesis_app_hash(w.el_header.hash_slow()));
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
        assert_eq!(generation_keys(&l1, &fx.params, &w).await.unwrap(), keys);
    }

    #[tokio::test]
    async fn unavailable_generation_key_list_leaves_the_bootstrap_unavailable() {
        let (fx, l1, _, w) = recovery_fixture(1, 6, 1);
        l1.state().call_fail = Some(L1Error::Rpc("pruned".into()));
        assert!(matches!(
            generation_keys(&l1, &fx.params, &w).await,
            Err(RecoveryError::Unavailable(_))
        ));
        l1.state().log_fail = Some(L1Error::Rpc("log range".into()));
        assert!(matches!(
            generation_keys(&l1, &fx.params, &w).await,
            Err(RecoveryError::Unavailable(_))
        ));
    }
}
