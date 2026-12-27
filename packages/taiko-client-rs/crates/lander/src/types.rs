//! The Inbox checkpoint a batch extends and the batch built on it.

use alloy_primitives::{Address, B256, U256};

use crate::{blob::PreparedBlobs, contracts::IEtnaInbox::LandInput};

/// Inbox facts read at `l1_block_hash`.
///
/// `checkpoint_*` hold the latest checkpoint c when read; inside a [`PreparedBatch`] they are
/// the batch's fixed parent p, while c may advance on L1.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LandingSnapshot {
    /// L1 block hash to which all Inbox reads are pinned.
    pub l1_block_hash: B256,
    /// Number of that L1 block.
    pub l1_block_number: u64,
    /// L1 chain id, a full uint256 in the statement.
    pub l1_chain_id: U256,
    /// L2 chain id.
    pub l2_chain_id: u64,
    /// Inbox proxy address.
    pub inbox: Address,
    /// Recovery generation.
    pub generation: u64,
    /// Checkpoint height (c when read, p in a batch).
    pub checkpoint_height: u64,
    /// Checkpoint L2 block hash.
    pub checkpoint_hash: B256,
    /// Checkpoint Comet hash from its landing record; zero only for the start write.
    pub checkpoint_comet_hash: B256,
    /// Configuration hash.
    pub config_hash: B256,
    /// The Inbox's `maxBatchBlocks`; a larger landing reverts.
    pub max_batch_blocks: u64,
}

/// The public inputs of one landing, fixed before it is proved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreparedBatch {
    /// Inbox state the batch extends; its `checkpoint_*` fields are the parent p.
    pub snapshot: LandingSnapshot,
    /// Hash of the L1 reference block.
    pub reference_hash: B256,
    /// The V1 ABI landing input.
    pub input: LandInput,
    /// Cut leaves of each height strictly inside (p, h); empty for a single-block landing.
    pub leaves: Vec<B256>,
    /// Sidecar and versioned blob hashes of the V6 payload.
    pub blobs: PreparedBlobs,
    /// Job identity: the V1 statement hash.
    pub statement_hash: B256,
}

impl PreparedBatch {
    /// The height h the landing ends at.
    pub fn last_height(&self) -> u64 {
        self.input.lastHeight.to()
    }

    /// The number of blocks in (p, h].
    pub fn block_count(&self) -> usize {
        self.leaves.len() + 1
    }
}
