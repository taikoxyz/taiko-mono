//! Immutable execution bodies written before their committed application state.

use super::{HeightLog, Record, Store, StoreError};
use crate::envelope::ExecutionBlock;

impl Store {
    /// The records of the finalized execution blocks' exact RLP.
    pub(crate) fn execution_blocks(&self) -> HeightLog {
        self.log("execution-block", StoreError::ExecutionConflict)
    }

    /// Reads one RLP block. Missing or corrupt data is unavailable, never chain authority.
    pub(crate) fn load_execution_block(
        &self,
        height: u64,
    ) -> Result<Record<ExecutionBlock>, StoreError> {
        let Some(body) = self.execution_blocks().read(height)? else { return Ok(Record::Missing) };
        Ok(match alloy_rlp::decode_exact::<ExecutionBlock>(&body) {
            Ok(block) if block.header.number == height => Record::Valid(block),
            Ok(block) => Record::Corrupt(format!("it holds height {}", block.header.number)),
            Err(error) => Record::Corrupt(error.to_string()),
        })
    }

    /// Durably records the finalized block before its AppState can be published.
    pub(crate) fn save_execution_block(&self, block: &ExecutionBlock) -> Result<(), StoreError> {
        self.execution_blocks().append(block.header.number, &alloy_rlp::encode(block))
    }

    /// Deletes the execution blocks below `floor`; bodies needed below it later are
    /// unavailable data, never a halt.
    pub(crate) fn prune_execution_blocks(&self, floor: u64) -> Result<usize, StoreError> {
        self.execution_blocks().prune_below(floor)
    }
}
