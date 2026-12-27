//! ABCI++ application for the Etna PoS chain.
//!
//! Stock CometBFT orders and finalizes blocks; this crate builds and validates them and drives
//! alethia-reth through the Engine API. Every L1 fact a block consumes travels inside it as a raw
//! L1 header plus EIP-1186 proofs, so replay reads no L1 state beyond anchor finality.

pub mod app;
pub mod config;
pub mod engine;
pub mod envelope;
pub mod fallback;
pub mod generation;
pub mod genesis;
pub mod l1;
pub mod metrics;
pub mod ownership;
pub mod rules;
pub mod server;
pub mod store;
pub mod switch;
pub mod types;
pub mod wire;

#[cfg(test)]
pub(crate) mod test_utils;

#[cfg(test)]
mod proptests;

/// `type(uint48).max`: the largest generation, L2 height and anchor L1 block number.
pub use etna_core::params::{MIN_MAX_ANCHOR_AGE, UINT48_MAX};
/// Signing set decision, signing domain, consensus keys and staking layout, from etna-core.
pub use etna_core::{committee, domain, key, staking};

pub use app::{App, AppOptions, Status, start::StartError};
pub use config::{ChainParams, ChainParamsExt, ConfigError, SwitchConfig};
pub use engine::{Engine, EngineError, PayloadVerdict, RpcEngine};
pub use envelope::{AnchorWitness, EtnaEnvelope, ExecutionBlock, single_envelope};
pub use generation::build_genesis;
pub use genesis::GenesisDoc;
pub use l1::{L1Source, RpcL1Source};
pub use metrics::AbciMetrics;
pub use rules::HeaderInputs;
pub use server::{ListenAddr, SAFETY_HALT_EXIT_CODE, ServerError, serve, serve_with};
pub use store::{AppState, FallbackReason, Signers, Store, TrustRoot};
pub use switch::l2_signal_service_address;
pub use types::{GenerationRecord, GenesisRecord};
