//! ABCI++ application for the Etna PoS chain.
//!
//! Stock CometBFT orders and finalizes blocks; this crate builds and validates them and drives
//! alethia-reth through the Engine API. Every L1 fact a block consumes travels inside it as a raw
//! L1 header plus EIP-1186 proofs, so replay reads no L1 state beyond anchor finality.

pub mod app;
pub mod committee;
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
/// Signing domain, consensus keys, `missBitmap`, staking layout and validator state, from
/// etna-core.
pub use etna_core::{domain, key, miss, staking};

pub use app::{
    AbciError, App, AppOptions, Status,
    start::{Start, StartError},
};
pub use config::{ChainParams, ChainParamsExt, ConfigError, ParamsError, SwitchConfig};
pub use engine::{
    Engine, EngineError, PayloadVerdict, RpcEngine, block_from_payload, rebuild_attributes,
};
pub use envelope::{
    AnchorWitness, ENVELOPE_VERSION, EnvelopeError, EtnaEnvelope, ExecutionBlock, single_envelope,
};
pub use generation::{GenerationStart, RecoveryStart, build_genesis, read_generation_start};
pub use genesis::{GenesisDoc, GenesisError, GenesisValidator};
pub use l1::{
    L1Error, L1HeaderError, L1Source, OwnFinality, RawL1Header, RpcL1Source, header_at,
    own_finality,
};
pub use metrics::AbciMetrics;
pub use rules::{ExpectedHeader, GenerationCheck, HeaderInputs, RuleViolation};
pub use server::{
    AbciHandler, AppService, ExitProcess, HaltHook, ListenAddr, SAFETY_HALT_EXIT_CODE, ServerError,
    serve, serve_with,
};
pub use store::{AppState, FallbackReason, SignerStatus, Signers, Store, StoreError, TrustRoot};
pub use switch::l2_signal_service_address;
pub use types::{
    AccountWitness, AnchorState, GenerationRecord, GenesisRecord, InboxFacts, ParentInfo,
    StorageProof,
};
