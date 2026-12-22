//! Decided chains above the contract fixture's start.
//!
//! The blocks are neither executed nor signed. The mock verifier accepts the statement it expects,
//! so a landing needs only linked headers, their anchors and Comet hashes.

use std::sync::Arc;

use abci::{
    ExecutionBlock, RpcL1Source,
    l1::source::L1Source,
    rules::{ExtraData, encode_extra_data},
};
use alloy_consensus::Header;
use alloy_primitives::{U256, keccak256};
use anyhow::{Context, Result, ensure};
use async_trait::async_trait;
use lander::{
    LanderError, PreparedBatch,
    batch::BatchBuilder,
    comet::{CometSource, CometStatus, DecidedBlock},
    l1::{LandingSource, RpcLandingSource},
};

use super::contracts::{ContractFixture, L2_CHAIN_ID};

/// The decided chain of generation 0 from the start S: `headers[i]` is height S + i and
/// `blocks[i]` is height S + 1 + i.
#[derive(Clone)]
pub struct FixtureChain {
    pub chain_id: String,
    pub headers: Vec<Header>,
    pub blocks: Vec<DecidedBlock>,
}

impl FixtureChain {
    /// The empty chain above `fixture.parent_header`.
    pub fn new(fixture: &ContractFixture) -> Result<Self> {
        Ok(Self {
            chain_id: abci::domain::chain_id(&abci::domain::DeploymentDomain {
                l1_chain_id: fixture.params.l1_chain_id,
                l2_chain_id: U256::from(L2_CHAIN_ID),
                inbox: fixture.inbox,
                generation: 0,
            })?,
            headers: vec![fixture.parent_header.clone()],
            blocks: Vec::new(),
        })
    }

    pub fn head(&self) -> u64 {
        self.headers.last().expect("the start header").number
    }

    /// Decides empty blocks up to `last`, anchored to the finalized L1 block.
    pub async fn extend(&mut self, fixture: &ContractFixture, last: u64) -> Result<()> {
        let anchor = RpcL1Source::new(fixture.anvil.provider.clone()).finalized_number().await?;
        while self.head() < last {
            let parent = self.headers.last().expect("the start header");
            let header = Header {
                number: parent.number + 1,
                parent_hash: parent.hash_slow(),
                timestamp: parent.timestamp + 1,
                state_root: keccak256(parent.state_root),
                extra_data: encode_extra_data(&ExtraData {
                    basefee_sharing_pctg: 100,
                    generation: 0,
                    anchor,
                    miss_bitmap: 0,
                })?,
                ..Header::default()
            };
            self.blocks.push(DecidedBlock {
                comet_hash: keccak256(header.hash_slow()),
                execution: ExecutionBlock { header: header.clone(), transactions: vec![] },
            });
            self.headers.push(header);
        }
        Ok(())
    }

    /// The batch from the Inbox's checkpoint to `last`.
    pub async fn prepare(&self, fixture: &ContractFixture, last: u64) -> Result<PreparedBatch> {
        ensure!(last <= self.head(), "height {last} is not decided");
        let l1 =
            Arc::new(RpcLandingSource::new(fixture.anvil.provider.clone(), fixture.params.clone()));
        let snapshot = l1.snapshot().await?;
        BatchBuilder::new(Arc::new(self.clone()), l1, usize::MAX)
            .prepare(snapshot, last, usize::MAX)
            .await?
            .context("empty fixture batch")
    }
}

#[async_trait]
impl CometSource for FixtureChain {
    async fn status(&self) -> lander::Result<CometStatus> {
        Ok(CometStatus { chain_id: self.chain_id.clone(), height: self.head() })
    }

    async fn block(&self, height: u64) -> lander::Result<DecidedBlock> {
        self.blocks
            .iter()
            .find(|block| block.execution.header.number == height)
            .cloned()
            .ok_or_else(|| LanderError::Unavailable(format!("fixture block {height}")))
    }
}
