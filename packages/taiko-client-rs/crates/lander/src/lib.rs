#![cfg_attr(not(test), deny(missing_docs, clippy::missing_docs_in_private_items))]
#![cfg_attr(test, allow(missing_docs, clippy::missing_docs_in_private_items))]
//! Permissionless Etna landing: authenticated batches, bound blobs, proofs and submission.

/// Blob sidecars in Unzen's blob encoding, shared with the `protocol` crate.
pub mod blob;
/// Canonical execution-only public DA with bounded private certificate projection.
pub mod codec;
/// zlib helpers of the V6 landing payload.
pub mod compression;
/// Bindings of the Etna Inbox interface the lander calls, generated from the pinned artifact.
pub mod contracts;
/// Classified errors shared by the lander's components.
pub mod error;
/// Asynchronous proof-provider boundary and explicitly dummy implementation.
pub mod proof;
/// Raiko2 SGX proofs from the main Raiko2 service.
pub mod raiko2;
/// Exact V1 public statement encoding and hashing.
pub mod statement;
/// Immutable contexts shared by collectors and proof providers.
pub mod types;

pub use error::{LanderError, Result};
pub use proof::{DummyProofProvider, ProofError, ProofProvider, ProofRequest};
pub use types::{CertifiedBlock, LandingSnapshot, Limits, PreparedBatch, SidecarMode};

#[cfg(test)]
pub(crate) mod test_utils;

#[cfg(test)]
mod proptests;

/// Operator limits, fees, deadlines and endpoint validation.
pub mod config;
/// Hash-pinned L1 and public L2 source adapters.
pub mod l1;
/// Landing transactions through the base transaction manager.
pub mod tx;

/// Immutable authenticated batch assembly and complete-prefix selection.
pub mod batch;
/// Bounded HTTP CometBFT source and read-only collector trait.
pub mod comet;
/// Authenticated CometBFT validator sets for certificate verification.
pub mod committee;
/// CometBFT certificate and exact block consistency validation.
pub mod validate;

/// Prometheus gauges for progress, batches and retries.
pub mod metrics;

/// The collect, prove and land loop.
pub mod runner;

/// The encoded-size bound of retained execution headers.
pub mod history;

/// Lossless native stock-Comet certificates and key-bearing block evidence.
pub mod native;

/// Own-L1 authentication of a landed checkpoint and its EL header context for the EL bootstrap.
pub mod el_bootstrap;
