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

pub(crate) fn decided(height: u64, parent: B256, anchor: u64) -> DecidedBlock {
    DecidedBlock {
        comet_hash: keccak256([b"comet".as_slice(), &height.to_be_bytes()].concat()),
        execution: block(height, parent, anchor),
    }
}

fn l1_hash(number: u64, branch: u64) -> B256 {
    B256::from(U256::from(number) | (U256::from(branch) << 128))
}

pub(crate) struct State {
    pub(crate) snapshot: LandingSnapshot,
    pub(crate) landings: BTreeMap<u64, LandingRecord>,
    pub(crate) blocks: BTreeMap<u64, DecidedBlock>,
    pub(crate) tip: u64,
    pub(crate) chain_id: String,
    pub(crate) block_reads: Vec<u64>,
    pub(crate) comet_down: bool,
    pub(crate) finalized: u64,
    pub(crate) reference_current: bool,
    pub(crate) branch: u64,
    pub(crate) fork: u64,
    pub(crate) reorg_after_snapshot: bool,
}

impl State {
    pub(crate) fn l1_hash(&self, number: u64) -> B256 {
        l1_hash(number, if number <= self.fork { 0 } else { self.branch })
    }

    pub(crate) fn at_l1(&mut self, number: u64) {
        self.snapshot.l1_block_number = number;
        self.snapshot.l1_block_hash = self.l1_hash(number);
    }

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

    pub(crate) fn checkpoint(&mut self, height: u64) {
        let record = self.landings[&height];
        self.snapshot.checkpoint_height = height;
        self.snapshot.checkpoint_hash = record.el_hash;
        self.snapshot.checkpoint_comet_hash = record.comet_hash;
    }
}

pub(crate) struct Chain(Mutex<State>);

impl Chain {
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

    pub(crate) fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    pub(crate) fn inbox(&self) -> LandingSnapshot {
        self.state().snapshot.clone()
    }
}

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

pub(crate) async fn batch() -> PreparedBatch {
    let chain = std::sync::Arc::new(Chain::new(0, 12));
    crate::batch::BatchBuilder::new(chain.clone(), chain.clone(), 12)
        .prepare(chain.inbox(), 12, usize::MAX)
        .await
        .unwrap()
        .unwrap()
}
