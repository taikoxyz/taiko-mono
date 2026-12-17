//! Read-only authentication of a requested generation; no file, process or EL change.
use super::{
    RecoveryCommandError,
    plan::{Deployment, RECOVERY_PLAN_SCHEMA, RecoveryPlan},
};
use abci::{
    ChainParams, Engine, L1Source,
    l1::ReadBounded,
    recovery::{
        authenticate_recovery, build_recovery_genesis, check_recovery_canonicality,
        verify_recovery_witness,
    },
};
use std::{sync::Arc, time::Duration};

/// Deadline of each L1 read. Only single reads are bounded: a backward log scan for an old
/// fallback key list makes many reads and must be able to finish.
pub(crate) const L1_READ_DEADLINE: Duration = Duration::from_secs(30);
/// Deadline of the read-only EL state check at c.
const READ_DEADLINE: Duration = Duration::from_secs(10);

/// The own L1 at `url`; its HTTP timeout is at least [`L1_READ_DEADLINE`].
pub fn own_l1(url: url::Url) -> abci::RpcL1Source {
    abci::RpcL1Source::new(rpc::client::connect_http_with_timeout(
        url,
        rpc::client::http_timeout_for(L1_READ_DEADLINE),
    ))
}

/// Authenticates `generation` on own finalized L1 and returns its plan (RECOV-8.2-4,
/// RECOV-8.4-2/7..9, SYNC-9-16, RECOV-8-14). Read-only; InitChain repeats every check.
///
/// An EL without the settled block at c is [`RecoveryCommandError::StartNotHeld`], never
/// invalid evidence (RECOV-8.1-7).
pub async fn prepare<L: L1Source, E: Engine + ?Sized>(
    params: &ChainParams,
    generation: u64,
    l1: Arc<L>,
    engine: &E,
) -> Result<RecoveryPlan, RecoveryCommandError> {
    if generation == 0 || generation >= 1 << 48 {
        return Err(RecoveryCommandError::Parse("nonzero uint48 generation"));
    }
    let l1 = ReadBounded { l1, limit: L1_READ_DEADLINE };
    let witness = authenticate_recovery(&l1, engine, params, generation).await?;
    let genesis = build_recovery_genesis(&l1, engine, params, generation).await?;
    let recovery = verify_recovery_witness(&witness, params)?;
    match tokio::time::timeout(READ_DEADLINE, engine.historical_state_available(recovery.el_hash))
        .await
    {
        Ok(Ok(true)) => {}
        Ok(Err(error)) if error.is_integrity_failure() => return Err(RecoveryCommandError::Invalid),
        _ => return Err(RecoveryCommandError::Missing("EL state at c")),
    }
    check_recovery_canonicality(&l1, params, &witness).await?;
    let plan = RecoveryPlan {
        schema_version: RECOVERY_PLAN_SCHEMA,
        deployment: Deployment::from(params),
        witness: alloy_rlp::encode(&witness).into(),
        recovery,
        genesis: genesis.to_json_pretty().into_bytes().into(),
    };
    plan.validate()?;
    Ok(plan)
}
