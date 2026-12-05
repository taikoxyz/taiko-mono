//! Pure genesis verification shared by the document builder and ABCI initialization.

use alloy_primitives::B256;

use super::GenesisError;
use crate::{
    config::ChainParams,
    l1::{RawL1Header, verify_genesis_inbox, witness::anchor_state},
    types::{AccountWitness, AnchorState, GenerationTiming, GenesisRecord},
};

/// Authenticated bootstrap facts of the deployment.
pub(crate) struct GenesisContext {
    /// The initialized Inbox's genesis record, with the Etna start height S.
    pub(crate) genesis: GenesisRecord,
    /// The L1 initialization header and its proven Inbox facts.
    pub(crate) anchor: AnchorState,
    /// Generation 0's origin `fallbackKeysHash`; its list signs S + 1 and S + 2.
    pub(crate) fallback_keys_hash: B256,
    /// Generation 0's origin forced inclusion timing.
    pub(crate) timing: GenerationTiming,
}

/// Verifies the deployment context for starting generation zero, including its origin timing
/// bounds. The caller authenticates the header's canonicality and finality.
pub(crate) fn verify_context(
    header: &RawL1Header,
    inbox: &AccountWitness,
    params: &ChainParams,
) -> Result<GenesisContext, GenesisError> {
    let context = verify_deployment_context(header, inbox, params)?;
    if context.anchor.inbox.recovery_generation != 0 {
        return Err(GenesisError::UnsupportedRecovery("generation must be zero".into()));
    }
    if !context.timing.is_valid() {
        return Err(GenesisError::Witness(Box::new(
            crate::l1::WitnessError::InvalidForcedInclusionConfig {
                delay: context.timing.forced_inclusion_delay,
                max_anchor_age: context.timing.max_anchor_age,
            },
        )));
    }
    Ok(context)
}

/// Verifies immutable deployment facts, allowing recovery in the initialization L1 block.
///
/// Generation 0's timing is returned unchecked, so it never blocks a later generation; starting
/// generation zero must use `verify_context`. Canonicality and finality are the caller's.
pub(crate) fn verify_deployment_context(
    header: &RawL1Header,
    inbox: &AccountWitness,
    params: &ChainParams,
) -> Result<GenesisContext, GenesisError> {
    let (genesis, facts, origin) = verify_genesis_inbox(header.state_root(), inbox, params.inbox)?;
    if header.number() != genesis.l1_0 {
        return Err(GenesisError::InitializationMismatch {
            l1_0: header.number(),
            proven: genesis.l1_0,
        });
    }
    if origin.l1_timestamp != header.timestamp() {
        return Err(GenesisError::Witness(Box::new(crate::l1::WitnessError::InvalidOrigin)));
    }
    let local = params.config_hash();
    if local != genesis.config_hash {
        return Err(GenesisError::ConfigMismatch { local, proven: genesis.config_hash });
    }
    Ok(GenesisContext {
        genesis,
        anchor: anchor_state(header, facts),
        fallback_keys_hash: origin.fallback_keys_hash,
        timing: origin.timing,
    })
}
