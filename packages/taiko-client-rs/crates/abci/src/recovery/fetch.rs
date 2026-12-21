//! Nonmutating recovery discovery and retained-evidence reauthentication against own L1.

use super::{
    RECOVERY_WITNESS_VERSION, RecoveryError, RecoveryWitness,
    verify::{LIMIT, check_current_generation, check_generation, invalid, observation},
    verify_recovery_witness,
};
use crate::{
    ChainParams, GenesisWitness, L1Source,
    engine::ExecutionHistory,
    l1::{
        OwnFinality, header_at,
        layout::{inbox, word_u48},
        own_finality_at,
    },
};
use alloy_consensus::Header;
use alloy_primitives::U256;

/// Reads an EL header without building, executing payloads or changing forkchoice.
async fn el_header<E: ExecutionHistory + ?Sized>(
    engine: &E,
    height: u64,
) -> Result<Option<Header>, RecoveryError> {
    let header = engine.header_by_number(height).await?;
    if header.as_ref().is_some_and(|header| header.number != height) {
        return Err(invalid("EL answered with another height"));
    }
    Ok(header)
}

/// Acquires and verifies the explicitly requested fixed recovery start from the operator's L1.
///
/// Discovery reads never authorize: exact proofs bind every fact, and all L1 headers are checked
/// final and canonical. EL operations read headers only.
pub async fn authenticate_recovery<L: L1Source + ?Sized, E: ExecutionHistory + ?Sized>(
    l1: &L,
    engine: &E,
    params: &ChainParams,
    generation: u64,
) -> Result<RecoveryWitness, RecoveryError> {
    authenticate_recovery_with_headers(l1, params, generation, |height| el_header(engine, height))
        .await
}

/// [`authenticate_recovery`] through a read-only header reader instead of Engine access.
/// A reader without the landing's block at c yields [`RecoveryError::StartNotHeld`].
pub async fn authenticate_recovery_with_headers<L, F, Fut>(
    l1: &L,
    params: &ChainParams,
    generation: u64,
    header: F,
) -> Result<RecoveryWitness, RecoveryError>
where
    L: L1Source + ?Sized,
    F: Fn(u64) -> Fut,
    Fut: std::future::Future<Output = Result<Option<Header>, RecoveryError>>,
{
    check_generation(generation)?;
    let finalized = l1.finalized_number().await?;
    let finalized_header = header_at(l1, finalized).await?;
    let generation_slots = inbox::generation_slots(generation);
    let c = l1.storage_at(params.inbox, generation_slots[0], finalized).await?;
    if c >= U256::from(LIMIT) {
        return Err(invalid("discovered start height exceeds uint48"));
    }
    let c = c.to::<u64>();
    let finalized_inbox =
        l1.account_witness(params.inbox, &inbox::recovery_slots(generation, c), finalized).await?;
    // Decode only after the proof verifies. Immutable words are checked against L1_0 below.
    if finalized_inbox.address != params.inbox {
        return Err(invalid("wrong discovery Inbox"));
    }
    let storage = crate::l1::mpt::verify_account_witness(
        finalized_header.state_root(),
        &finalized_inbox,
        &inbox::recovery_slots(generation, c),
    )
    .map_err(invalid)?;
    check_current_generation(
        storage.get(inbox::slot(inbox::RECOVERY_GENERATION)).expect("verified slot"),
        generation,
    )?;
    let [start_slot, l1_0_slot, ..] = inbox::generation_slots(0);
    let l1_0 = word_u48(storage.get(l1_0_slot).expect("verified slot"), 0);
    if l1_0 > finalized {
        return Err(RecoveryError::Unavailable("initialization is not final".into()));
    }
    let start_height = word_u48(storage.get(start_slot).expect("verified slot"), 0);
    let l1_header = header_at(l1, l1_0).await?;
    let genesis_inbox =
        l1.account_witness(params.inbox, &inbox::genesis_slots(start_height), l1_0).await?;
    crate::genesis::verify_deployment_context(&l1_header, &genesis_inbox, params).map_err(|e| {
        match e {
            crate::GenesisError::ConfigMismatch { local, proven } => {
                RecoveryError::ConfigMismatch { local, proven }
            }
            other => invalid(other),
        }
    })?;
    let genesis = GenesisWitness { l1_header, inbox: genesis_inbox };
    // Authenticate current generation and fixed R before fetching its history or EL headers.
    let mut w = RecoveryWitness {
        version: RECOVERY_WITNESS_VERSION,
        generation,
        recovery_inbox: finalized_inbox.clone(),
        genesis,
        finalized_header: finalized_header.clone(),
        finalized_inbox,
        recovery_header: finalized_header,
        el_header: Header { number: c, ..Header::default() },
        parent_headers: vec![],
    };
    let observed = observation(&w.finalized_header, &w.finalized_inbox, &w, params)?;
    let r = observed.record.l1_number;
    if r > finalized {
        return Err(RecoveryError::Unavailable(format!("R {r} is not final at {finalized}")));
    }
    w.recovery_header = header_at(l1, r).await?;
    w.recovery_inbox =
        l1.account_witness(params.inbox, &inbox::recovery_slots(generation, c), r).await?;
    // Another block at c, or none, is the reader's own chain, not evidence against the landing.
    w.el_header = header(c)
        .await?
        .filter(|header| header.hash_slow() == observed.landing.el_hash)
        .ok_or(RecoveryError::StartNotHeld { height: c, el_hash: observed.landing.el_hash })?;
    if c > 0 {
        let parent = header(c - 1)
            .await?
            .ok_or_else(|| RecoveryError::Unavailable(format!("EL header {} missing", c - 1)))?;
        w.parent_headers.push(parent);
    }
    check_recovery_canonicality(l1, params, &w).await?;
    Ok(w)
}

/// Reauthenticates retained evidence against current own-L1 finality, generation and fixed c/R.
/// Any newer generation invalidates the witness. No Engine calls, no local writes.
pub async fn check_recovery_canonicality<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    w: &RecoveryWitness,
) -> Result<(), RecoveryError> {
    verify_recovery_witness(w, params)?;
    // One finalized read bounds every check below, so a receding later answer cannot split them.
    let finalized = l1.finalized_number().await?;
    for header in [&w.genesis.l1_header, &w.recovery_header, &w.finalized_header] {
        match own_finality_at(l1, finalized, header.number(), header.hash()).await? {
            OwnFinality::Canonical => {}
            OwnFinality::NotFinal { .. } => {
                return Err(RecoveryError::Unavailable(format!(
                    "L1 header {} is not final at {finalized}",
                    header.number()
                )));
            }
            OwnFinality::OffChain { .. } => {
                return Err(invalid("retained L1 header is not canonical"));
            }
        }
    }
    let header = header_at(l1, finalized).await?;
    // At `finalized` itself only `Canonical` or `OffChain` can result.
    if own_finality_at(l1, finalized, finalized, header.hash()).await? != OwnFinality::Canonical {
        return Err(invalid("current finalized header is not canonical"));
    }
    let proof = l1
        .account_witness(
            params.inbox,
            &inbox::recovery_slots(w.generation, w.el_header.number),
            finalized,
        )
        .await?;
    let current = observation(&header, &proof, w, params)?;
    let retained = observation(&w.recovery_header, &w.recovery_inbox, w, params)?;
    if current != retained {
        return Err(invalid("current generation start or landing changed"));
    }
    Ok(())
}
