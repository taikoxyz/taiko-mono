//! Re-feeding locally committed payloads without trusting a peer or an uncommitted proposal.

use std::time::Duration;

use super::{AbciError, App, within};
use crate::{
    engine::{Engine, PayloadVerdict},
    envelope::ExecutionBlock,
    l1::L1Source,
    store::{AppState, Record, Store},
};

/// What one attempt to restore the committed execution suffix achieved
/// ([`App::restore_committed_execution`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum SuffixRestore {
    /// The EL serves the committed head again, or already did.
    Restored,
    /// Re-executing needs material at this height that is unavailable (a retained body, or the
    /// EL's own block and state at the start or execution floor).
    Missing(u64),
    /// The EL answered `SYNCING` to the committed payload at this height.
    Syncing(u64),
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Checks or synchronously repairs the execution parent, reporting an unavailable one.
    pub(super) async fn execution_parent_ready(&self, state: &AppState) -> Result<bool, AbciError> {
        parent_repair_result(self.check_or_repair_execution_parent(state).await, state.last_height)
    }

    /// Repairs only a proven missing parent and checks its canonical identity again afterward.
    async fn check_or_repair_execution_parent(&self, state: &AppState) -> Result<bool, AbciError> {
        if committed_parent_present(self.engine(), state, self.opts.engine_timeout).await? {
            return Ok(true);
        }
        self.nudge_committed_head(state.last_height, state).await?;
        committed_parent_present(self.engine(), state, self.opts.engine_timeout).await
    }

    /// Re-feeds the committed suffix.
    pub(super) async fn restore_committed_execution(
        &self,
        state: &AppState,
    ) -> Result<SuffixRestore, AbciError> {
        restore_execution_suffix(self.engine(), &self.store, state, self.opts.engine_timeout).await
    }
}

/// Preserves typed repair failures while mapping transient acquisition to unavailable state.
fn parent_repair_result(result: Result<bool, AbciError>, height: u64) -> Result<bool, AbciError> {
    match result {
        Ok(ready) => Ok(ready),
        Err(error) if super::classify(&error) == super::ErrorClass::MissingData => {
            tracing::warn!(height, %error, "committed execution parent unavailable");
            Ok(false)
        }
        Err(error) if super::classify(&error) == super::ErrorClass::Contradiction => {
            Err(super::contradiction_halt(error))
        }
        Err(error) => Err(error),
    }
}

/// Reads the exact canonical parent; an alternate served hash is a contradiction.
async fn committed_parent_present<E: Engine>(
    engine: &E,
    state: &AppState,
    timeout: Duration,
) -> Result<bool, AbciError> {
    match within("EL proposal parent", timeout, engine.header_by_number(state.last_height)).await? {
        Some(header) if header.hash_slow() == state.parent.hash => Ok(true),
        Some(_) => Err(AbciError::SafetyHalt(format!(
            "execution parent at {} contradicts committed hash {}",
            state.last_height, state.parent.hash
        ))),
        None => Ok(false),
    }
}

/// Authenticates backward from the committed head to a stateful ancestor, then re-feeds bodies
/// forward. Nothing at or below the floor is replayed; forkchoice never changes.
async fn restore_execution_suffix<E: Engine>(
    engine: &E,
    store: &Store,
    state: &AppState,
    timeout: Duration,
) -> Result<SuffixRestore, AbciError> {
    let floor = state.execution_floor.map_or(state.start_height(), |floor| floor.number);
    let mut number = state.last_height;
    let mut expected = state.parent.hash;
    loop {
        let header =
            within("EL recovery ancestor", timeout, engine.header_by_number(number)).await?;
        if let Some(header) = header {
            if header.hash_slow() != expected {
                return Err(AbciError::SafetyHalt(format!(
                    "execution recovery ancestor at {number} contradicts committed hash {expected}"
                )));
            }
            if within(
                "EL recovery ancestor state",
                timeout,
                engine.historical_state_available(expected),
            )
            .await?
            {
                break;
            }
        }
        if number <= floor {
            return Ok(SuffixRestore::Missing(number));
        }
        let Some(block) = execution_recovery_body(store, number)? else {
            return Ok(SuffixRestore::Missing(number));
        };
        if block.header.hash_slow() != expected {
            return Err(AbciError::SafetyHalt(format!(
                "durable execution block at {number} contradicts committed hash {expected}"
            )));
        }
        expected = block.header.parent_hash;
        number -= 1;
    }
    if number == state.last_height {
        return Ok(SuffixRestore::Restored);
    }
    tracing::info!(
        from = number + 1,
        to = state.last_height,
        "restoring committed execution suffix from durable local payloads"
    );
    // Re-read one body at a time to keep memory bounded.
    let mut parent = expected;
    for height in number + 1..=state.last_height {
        let Some(block) = execution_recovery_body(store, height)? else {
            return Ok(SuffixRestore::Missing(height));
        };
        if block.header.parent_hash != parent {
            return Err(AbciError::SafetyHalt(format!(
                "durable execution parent changed during recovery at {height}"
            )));
        }
        parent = block.header.hash_slow();
        match within("EL recovery newPayload", timeout, engine.new_payload(&block)).await? {
            PayloadVerdict::Valid => {}
            PayloadVerdict::Syncing => return Ok(SuffixRestore::Syncing(height)),
            PayloadVerdict::Invalid(reason) => {
                return Err(AbciError::SafetyHalt(format!(
                    "execution engine rejected committed recovery payload {}: {reason}",
                    block.header.number
                )))
            }
        }
    }
    if parent != state.parent.hash {
        return Err(AbciError::SafetyHalt(
            "durable execution suffix changed its committed head during recovery".into(),
        ));
    }
    Ok(SuffixRestore::Restored)
}

/// Loads and checks one execution body; invalid content halts, a missing or corrupt record is
/// unavailable.
fn execution_recovery_body(
    store: &Store,
    height: u64,
) -> Result<Option<ExecutionBlock>, AbciError> {
    let block = match store.load_execution_block(height)? {
        Record::Valid(block) => block,
        missing => {
            tracing::warn!(
                height,
                ?missing,
                "committed execution body unavailable for EL recovery"
            );
            return Ok(None);
        }
    };
    super::check_execution_size(&block).map_err(|error| {
        AbciError::SafetyHalt(format!("invalid durable execution block: {error}"))
    })?;
    crate::engine::convert::rebuild_attributes(&block).map_err(|error| {
        AbciError::SafetyHalt(format!("invalid durable execution body: {error}"))
    })?;
    Ok(Some(block))
}
