#![cfg_attr(not(test), deny(missing_docs, clippy::missing_docs_in_private_items))]
#![cfg_attr(test, allow(missing_docs, clippy::missing_docs_in_private_items))]
//! Permissionless Etna landing: batches of decided blocks, their blobs, proofs and submission.
//!
//! The lander trusts the operator's own CometBFT and L1 nodes. The proof and the Inbox verify
//! every batch.

/// Whole-block selection and batch assembly.
pub mod batch;
/// Blob sidecars in Unzen's blob encoding, shared with the `protocol` crate.
pub mod blob;
/// The execution-only V6 payload.
pub mod codec;
/// Decided blocks over CometBFT's JSON-RPC.
pub mod comet;
/// Bindings of the Etna Inbox interface the lander calls, generated from the pinned artifact.
pub mod contracts;
/// Classified errors shared by the lander's components.
pub mod error;
/// Hash-pinned Inbox reads and the L1 reference block.
pub mod l1;
/// Prometheus metrics of the lander.
pub mod metrics;
/// Asynchronous proof-provider boundary and explicitly dummy implementation.
pub mod proof;
/// Raiko2 SGX proofs from the main Raiko2 service.
pub mod raiko2;
/// Signing through op-signer over mutual TLS.
pub mod remote_signer;
/// The collect, prove and land loop.
pub mod runner;
/// Exact V1 public statement encoding and hashing.
pub mod statement;
/// Landing transactions through the base transaction manager.
pub mod tx;
/// The Inbox snapshot and the prepared batch.
pub mod types;

pub use error::{LanderError, Result};
pub use proof::{DummyProofProvider, ProofError, ProofProvider};
pub use types::{LandingSnapshot, PreparedBatch};

#[cfg(test)]
pub(crate) mod test_utils;
