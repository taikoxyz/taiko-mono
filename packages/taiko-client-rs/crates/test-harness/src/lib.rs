//! Docker devnet harness for the Etna PoS `abci` app.
//!
//! [`Devnet::start`] boots one throw-away devnet per test: an anvil L1 with a planted Inbox whose
//! `minTotalStake` is 2^256 − 1 ([`Planter`]), and per validator one alethia-reth EL and one
//! CometBFT node (docker containers on a private network) plus one in-process `abci` app on its
//! own OS thread and tokio runtime, so a test can stop and restart it ([`Devnet::app_stop`],
//! [`Devnet::app_start`], [`Devnet::node_stop`]). A background fake lander advances only
//! `lastCheckpoint`; scenarios plant forced inclusion entries
//! ([`Planter::plant_forced_transaction`]) and stake through [`Staking`].
//!
//! [`Devnet::stop`] and dropping a [`Devnet`] remove the containers, the network and the
//! temporary directories. A drop without a successful stop first prints each app's halt reason
//! and the tail of every container's log, as does a failed [`Devnet::wait_for_height`].

mod anvil;
mod app;
mod boot;
mod cleanup;
mod cometbft;
mod consensus;
mod devnet;
mod docker;
pub mod genesis;
mod keys;
mod l1;
mod l2;
mod lander;
mod planter;
mod signer;
mod staking;
mod wait;

pub use anvil::StandaloneAnvil;
pub use cometbft::{CmtClient, CmtStatus, CmtValidator};
pub use consensus::ContractConsensus;
pub use devnet::{Devnet, DevnetSpec, init_tracing};
pub use genesis::{EtnaGenesis, StandaloneReth};
pub use keys::{NodeKey, ValidatorKey, full_node_key, node_keys, validator_keys};
pub use l1::{anvil_request, block_number, finalized_number, mine_l1_blocks, set_interval_mining};
pub use l2::{
    DEV_KEY, anchor_of, dev_signer, extra_data_of, first_anchored_at, send_transfer, sign_transfer,
};
pub use planter::{InboxValues, NextBlock, PlantedEntry, Planter};
pub use signer::{
    init_signer_domains_log, init_signer_state, signer_binary, signer_domains_log, signer_hrs,
    supervisor_command, test_comet_manifest,
};
pub use staking::{
    Bond, IEtnaStaking, Registration, STAKER_KEYS, Staking, StakingParams, registration_preimage,
    staker,
};
pub use wait::{Fatal, wait_until};

/// Explicitly unavailable EL for tests that must never require execution evidence.
pub mod unavailable_engine;
