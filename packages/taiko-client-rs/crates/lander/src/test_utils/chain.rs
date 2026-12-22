//! A decided chain and the L1 it lands on, in memory.

use std::{
    collections::BTreeMap,
    sync::{Mutex, MutexGuard},
};

use abci::{
    ChainParams, ChainParamsExt, ExecutionBlock,
    domain::{DeploymentDomain, chain_id},
    l1::layout::inbox::LandingRecord,
    rules::{ExtraData, encode_extra_data},
};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, U256, keccak256};
use async_trait::async_trait;

use crate::{
    LanderError, Result,
    comet::{CometSource, CometStatus, DecidedBlock},
    l1::LandingSource,
    types::{LandingSnapshot, PreparedBatch},
};

/// Pseudo-random bytes, which deflate cannot shrink.
pub(crate) fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut state = seed | 1;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state >> 32) as u8
        })
        .collect()
}

/// An execution block of generation 0 with one transaction.
pub(crate) fn block(number: u64, parent_hash: B256, anchor: u64) -> ExecutionBlock {
    let extra_data = encode_extra_data(&ExtraData {
        basefee_sharing_pctg: 100,
        generation: 0,
        anchor,
        miss_bitmap: 0,
    })
    .unwrap();
    ExecutionBlock {
        header: Header {
            number,
            parent_hash,
            state_root: keccak256([b"state".as_slice(), &number.to_be_bytes()].concat()),
            extra_data,
            ..Default::default()
        },
        transactions: vec![noise(40, number).into()],
    }
}

/// [`block`], decided under a made-up Comet hash.
pub(crate) fn decided(height: u64, parent: B256, anchor: u64) -> DecidedBlock {
    DecidedBlock {
        comet_hash: keccak256([b"comet".as_slice(), &height.to_be_bytes()].concat()),
        execution: block(height, parent, anchor),
    }
}

/// The canonical hash of L1 block `number` on `branch`.
fn l1_hash(number: u64, branch: u64) -> B256 {
    B256::from(U256::from(number) | (U256::from(branch) << 128))
}

/// The nodes' state, which tests change between and during steps.
pub(crate) struct State {
    /// What the Inbox reports at the L1 head.
    pub(crate) snapshot: LandingSnapshot,
    /// The Inbox's landing records.
    pub(crate) landings: BTreeMap<u64, LandingRecord>,
    /// The decided blocks and the start they extend.
    pub(crate) blocks: BTreeMap<u64, DecidedBlock>,
    /// The height `/status` reports.
    pub(crate) tip: u64,
    /// The chain id `/status` reports.
    pub(crate) chain_id: String,
    /// The heights read from `/block`.
    pub(crate) block_reads: Vec<u64>,
    /// Whether every Comet read fails.
    pub(crate) comet_down: bool,
    /// The finalized L1 block.
    pub(crate) finalized: u64,
    /// Whether references are still usable.
    pub(crate) reference_current: bool,
    /// The canonical L1 branch; each branch rehashes every block above `fork`.
    pub(crate) branch: u64,
    /// The highest block every branch shares.
    pub(crate) fork: u64,
    /// Whether the next snapshot is reorganized out right after its read.
    pub(crate) reorg_after_snapshot: bool,
}

impl State {
    /// The canonical hash of L1 block `number`.
    pub(crate) fn l1_hash(&self, number: u64) -> B256 {
        l1_hash(number, if number <= self.fork { 0 } else { self.branch })
    }

    /// Moves the L1 head to `number`.
    pub(crate) fn at_l1(&mut self, number: u64) {
        self.snapshot.l1_block_number = number;
        self.snapshot.l1_block_hash = self.l1_hash(number);
    }

    /// Lands the decided blocks up to `height`.
    pub(crate) fn land(&mut self, height: u64) {
        let block = &self.blocks[&height];
        let record = LandingRecord {
            parent_height: self.snapshot.checkpoint_height,
            generation: self.snapshot.generation,
            el_hash: block.execution.header.hash_slow(),
            comet_hash: block.comet_hash,
        };
        self.landings.insert(height, record);
        self.checkpoint(height);
    }

    /// Moves the checkpoint to `height`'s record, leaving later records behind.
    pub(crate) fn checkpoint(&mut self, height: u64) {
        let record = self.landings[&height];
        self.snapshot.checkpoint_height = height;
        self.snapshot.checkpoint_hash = record.el_hash;
        self.snapshot.checkpoint_comet_hash = record.comet_hash;
    }
}

/// The operator's Comet and L1 nodes.
pub(crate) struct Chain(Mutex<State>);

impl Chain {
    /// An Inbox at L1 20 whose only record is the start write of `start`, with blocks decided up
    /// to `tip`. Anchors rise from L1 10 by one every six blocks, and L1 15 is finalized.
    pub(crate) fn new(start: u64, tip: u64) -> Self {
        let params = ChainParams::builtin(167_001).unwrap();
        let mut blocks = BTreeMap::new();
        let mut parent = keccak256("below the start");
        for height in start..=tip {
            let block = decided(height, parent, 10 + (height - start) / 6);
            parent = block.execution.header.hash_slow();
            blocks.insert(height, block);
        }
        let el_hash = blocks[&start].execution.header.hash_slow();
        let record =
            LandingRecord { parent_height: start, generation: 0, el_hash, comet_hash: B256::ZERO };
        let snapshot = LandingSnapshot {
            l1_block_hash: l1_hash(20, 0),
            l1_block_number: 20,
            l1_chain_id: U256::from(1),
            l2_chain_id: params.l2_chain_id,
            inbox: Address::repeat_byte(0x11),
            generation: 0,
            checkpoint_height: start,
            checkpoint_hash: el_hash,
            checkpoint_comet_hash: B256::ZERO,
            config_hash: params.config_hash(),
            max_batch_blocks: 120,
        };
        Self(Mutex::new(State {
            chain_id: comet_chain_id(&snapshot),
            snapshot,
            landings: [(start, record)].into(),
            blocks,
            tip,
            block_reads: vec![],
            comet_down: false,
            finalized: 15,
            reference_current: true,
            branch: 0,
            fork: 0,
            reorg_after_snapshot: false,
        }))
    }

    /// [`Self::new`] from S = 0, landed up to `checkpoint` and then recovered into `generation`.
    pub(crate) fn recovered(checkpoint: u64, tip: u64, generation: u64) -> Self {
        let chain = Self::new(0, tip);
        {
            let mut state = chain.state();
            state.land(checkpoint);
            state.snapshot.generation = generation;
            state.chain_id = comet_chain_id(&state.snapshot);
        }
        chain
    }

    /// The nodes' state.
    pub(crate) fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    /// The Inbox at the L1 head.
    pub(crate) fn inbox(&self) -> LandingSnapshot {
        self.state().snapshot.clone()
    }
}

/// The Comet chain id of the snapshot's generation.
fn comet_chain_id(snapshot: &LandingSnapshot) -> String {
    chain_id(&DeploymentDomain {
        l1_chain_id: snapshot.l1_chain_id,
        l2_chain_id: U256::from(snapshot.l2_chain_id),
        inbox: snapshot.inbox,
        generation: snapshot.generation,
    })
    .unwrap()
}

#[async_trait]
impl CometSource for Chain {
    async fn status(&self) -> Result<CometStatus> {
        let state = self.state();
        if state.comet_down {
            return Err(LanderError::Temporary("Comet is down".into()));
        }
        Ok(CometStatus { chain_id: state.chain_id.clone(), height: state.tip })
    }

    async fn block(&self, height: u64) -> Result<DecidedBlock> {
        let mut state = self.state();
        state.block_reads.push(height);
        state
            .blocks
            .get(&height)
            .cloned()
            .ok_or_else(|| LanderError::Unavailable(format!("no block at height {height}")))
    }
}

#[async_trait]
impl LandingSource for Chain {
    async fn snapshot(&self) -> Result<LandingSnapshot> {
        let mut state = self.state();
        let snapshot = state.snapshot.clone();
        if std::mem::take(&mut state.reorg_after_snapshot) {
            state.branch += 1;
        }
        Ok(snapshot)
    }

    async fn landing(&self, _: &LandingSnapshot, height: u64) -> Result<LandingRecord> {
        let empty = LandingRecord {
            parent_height: 0,
            generation: 0,
            el_hash: B256::ZERO,
            comet_hash: B256::ZERO,
        };
        Ok(self.state().landings.get(&height).copied().unwrap_or(empty))
    }

    async fn finalized_number(&self) -> Result<u64> {
        Ok(self.state().finalized)
    }

    /// As the RPC does, a block above the head is not found.
    async fn canonical_hash(&self, number: u64) -> Result<B256> {
        let state = self.state();
        if number > state.snapshot.l1_block_number {
            return Err(LanderError::Temporary(format!("L1 block {number} not found")));
        }
        Ok(state.l1_hash(number))
    }

    async fn validate_reference(&self, _: &LandingSnapshot, _: u64, _: B256) -> Result<()> {
        if self.state().reference_current {
            Ok(())
        } else {
            Err(LanderError::Stale("reference reorg".into()))
        }
    }
}

/// The batch of blocks 1 to 12 from the start S = 0.
pub(crate) async fn batch() -> PreparedBatch {
    let chain = std::sync::Arc::new(Chain::new(0, 12));
    crate::batch::BatchBuilder::new(chain.clone(), chain.clone(), 12)
        .prepare(chain.inbox(), 12, usize::MAX)
        .await
        .unwrap()
        .unwrap()
}
