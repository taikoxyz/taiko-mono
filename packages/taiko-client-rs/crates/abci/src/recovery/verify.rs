//! Pure cryptographic recovery evidence verification; canonicality is checked by the caller.

use super::{RECOVERY_WITNESS_VERSION, RecoveryError, RecoveryStart, RecoveryWitness};
use crate::{
    AccountWitness, ChainParams, GenesisError,
    genesis::{GenesisContext, verify_deployment_context},
    l1::{
        RawL1Header,
        layout::{inbox, word_u48},
        mpt::{VerifiedStorage, verify_account_witness},
    },
};
use alloy_primitives::{B256, U256};
use etna_core::types::GenerationRecord;

/// Strict upper bound of every generation record field and packed generation.
pub(super) const LIMIT: u64 = 1 << 48;

/// Authenticated generation record and landing words at one L1 root.
#[derive(PartialEq, Eq)]
pub(super) struct Observation {
    /// The generation's fixed generation record.
    pub(super) record: GenerationRecord,
    /// The full retained landing must agree at R and at the finalized observation.
    pub(super) landing: inbox::LandingRecord,
}

/// Converts proof or derivation failures into the invalid-evidence category.
pub(super) fn invalid(error: impl std::fmt::Display) -> RecoveryError {
    RecoveryError::Invalid(error.to_string())
}

/// Checks the explicit generation before using it for discovery or division.
pub(super) fn check_generation(generation: u64) -> Result<(), RecoveryError> {
    if generation == 0 || generation >= LIMIT {
        return Err(invalid("generation must be nonzero uint48"));
    }
    Ok(())
}

/// Rejects superseded or uncreated domains immediately after authenticating the generation slot.
pub(super) fn check_current_generation(
    generation: U256,
    requested: u64,
) -> Result<(), RecoveryError> {
    if generation >= U256::from(LIMIT) {
        return Err(invalid("reserved generation bits"));
    }
    let current = generation.to::<u64>();
    if current > requested {
        return Err(RecoveryError::Superseded { requested, current });
    }
    if current != requested {
        return Err(invalid("requested generation has not been created"));
    }
    Ok(())
}

/// Authenticates exact recovery slots and immutable deployment facts at one L1 header.
/// The caller has verified `w.genesis.inbox` against `L1_0` first.
pub(super) fn observation(
    header: &RawL1Header,
    proof: &AccountWitness,
    w: &RecoveryWitness,
    params: &ChainParams,
) -> Result<Observation, RecoveryError> {
    crate::l1::witness::check_contract(proof, params.inbox).map_err(invalid)?;
    let c = w.el_header.number;
    let storage =
        verify_account_witness(header.state_root(), proof, &inbox::recovery_slots(w.generation, c))
            .map_err(invalid)?;
    let generation = word(&storage, inbox::slot(inbox::RECOVERY_GENERATION));
    check_current_generation(generation, w.generation)?;
    // Every word initialization fixes must still equal its proof at L1_0.
    for slot in inbox::deployment_slots() {
        let original = w.genesis.inbox.storage.iter().find(|proof| proof.slot == slot);
        if original.map(|proof| proof.value) != Some(word(&storage, slot)) {
            return Err(invalid("immutable deployment facts changed"));
        }
    }
    let start = word_u48(word(&storage, inbox::slot(inbox::GENESIS_PACKED)), 0);
    let record = inbox::decode_generation_record(
        inbox::generation_slots(w.generation).map(|s| word(&storage, s)),
    )
    .ok_or_else(|| invalid("generation record exceeds uint48"))?;
    let rules = word(&storage, inbox::slot(inbox::RULES_SCHEDULE));
    if rules >> inbox::RulesSchedule::RESERVED_BIT != U256::ZERO {
        return Err(invalid("reserved rules schedule bits"));
    }
    if header.number() == record.l1_number {
        // The record at R is meaningful only under a ruleset this binary supports.
        crate::rules::check_supported_rules(rules, record.l1_timestamp)
            .map_err(|e| RecoveryError::Unavailable(e.to_string()))?;
    }
    // A missing record reads as zero words; `recover` always writes a nonzero `fallbackKeysHash`.
    if record.l1_number == 0 ||
        record.l1_number < w.genesis.l1_header.number() ||
        record.l1_timestamp == 0 ||
        record.fallback_keys_hash.is_zero() ||
        record.start_height != c ||
        record.start_height < start
    {
        return Err(invalid("missing or inconsistent fixed start"));
    }
    if record.max_anchor_age < crate::MIN_MAX_ANCHOR_AGE {
        return Err(invalid(crate::l1::WitnessError::InvalidMaxAnchorAge(record.max_anchor_age)));
    }
    let landing =
        inbox::LandingRecord::decode(inbox::landing_record_slots(c).map(|s| word(&storage, s)))
            .ok_or_else(|| invalid("reserved landing bits"))?;
    if landing.generation >= w.generation || !landing.valid_at(c, start) {
        return Err(invalid("invalid retained landing"));
    }
    let checkpoint = word(&storage, inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT));
    if checkpoint >= U256::from(LIMIT) || checkpoint < U256::from(c) {
        return Err(invalid("invalid checkpoint height"));
    }
    if checkpoint == U256::from(c) &&
        B256::from(word(&storage, inbox::slot(inbox::LAST_CHECKPOINT_HASH))) != landing.el_hash
    {
        return Err(invalid("current checkpoint contradicts retained start landing"));
    }
    Ok(Observation { record, landing })
}

/// Reads only a slot already authenticated by the exact-slot proof verifier.
fn word(storage: &VerifiedStorage, slot: B256) -> U256 {
    storage.get(slot).expect("slot belongs to the authenticated recovery set")
}

/// Verifies a recovery witness without I/O or Engine mutation.
///
/// The caller MUST independently authenticate canonicality and finality of all three L1
/// headers against its own L1 node and recheck the current generation before startup.
pub fn verify_recovery_witness(
    w: &RecoveryWitness,
    params: &ChainParams,
) -> Result<RecoveryStart, RecoveryError> {
    verify_recovery(w, params).map(|verified| verified.recovery)
}

/// Authenticate the recovery start and the immutable deployment genesis from the same proofs.
pub fn verify_recovery_deployment(
    w: &RecoveryWitness,
    params: &ChainParams,
) -> Result<(RecoveryStart, crate::GenesisRecord), RecoveryError> {
    verify_recovery(w, params).map(|v| (v.recovery, v.context.genesis))
}

/// What one [`verify_recovery`] authenticates.
pub(crate) struct VerifiedRecovery {
    /// The fixed recovery start, as [`verify_recovery_witness`] returns it.
    pub(crate) recovery: RecoveryStart,
    /// The immutable deployment context proven at `L1_0`, checked once.
    pub(crate) context: GenesisContext,
    /// The generation that originally created the retained landing at c.
    pub(super) landing_generation: u64,
}

/// [`verify_recovery_witness`], also returning the deployment context and landing generation.
pub(crate) fn verify_recovery(
    w: &RecoveryWitness,
    params: &ChainParams,
) -> Result<VerifiedRecovery, RecoveryError> {
    check_generation(w.generation)?;
    if w.version != RECOVERY_WITNESS_VERSION {
        return Err(invalid("unsupported recovery witness version"));
    }
    // The proof at L1_0 may already show a later generation: `recover` can share its L1 block.
    let context = verify_deployment_context(&w.genesis.l1_header, &w.genesis.inbox, params)
        .map_err(|e| match e {
            GenesisError::ConfigMismatch { local, proven } => {
                RecoveryError::ConfigMismatch { local, proven }
            }
            other => invalid(other),
        })?;
    let final_observed = observation(&w.finalized_header, &w.finalized_inbox, w, params)?;
    let observed = observation(&w.recovery_header, &w.recovery_inbox, w, params)?;
    if observed != final_observed ||
        observed.record.l1_number != w.recovery_header.number() ||
        observed.record.l1_timestamp != w.recovery_header.timestamp() ||
        observed.record.l1_number > w.finalized_header.number()
    {
        return Err(invalid("fixed start does not bind R and finalized observation"));
    }
    if w.el_header.hash_slow() != observed.landing.el_hash ||
        (observed.record.start_height == context.genesis.genesis_height &&
            (observed.landing.el_hash != context.genesis.genesis_hash ||
                w.el_header.state_root != context.genesis.genesis_state_root))
    {
        return Err(invalid("EL start header does not match retained landing"));
    }
    match (observed.record.start_height, w.parent_headers.as_slice()) {
        (0, []) => {}
        (height, [parent])
            if height > 0 &&
                parent.number == height - 1 &&
                parent.hash_slow() == w.el_header.parent_hash &&
                parent.timestamp < w.el_header.timestamp => {}
        _ => return Err(invalid("missing or inconsistent EL parent header")),
    }
    Ok(VerifiedRecovery {
        recovery: RecoveryStart {
            generation: w.generation,
            height: observed.record.start_height,
            l1_number: observed.record.l1_number,
            l1_timestamp: observed.record.l1_timestamp,
            el_hash: observed.landing.el_hash,
            state_root: w.el_header.state_root,
            comet_hash: observed.landing.comet_hash,
            fallback_keys_hash: observed.record.fallback_keys_hash,
            max_anchor_age: observed.record.max_anchor_age,
        },
        context,
        landing_generation: observed.landing.generation,
    })
}
