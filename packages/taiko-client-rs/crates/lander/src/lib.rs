//! Permissionless Etna landing: batches of decided blocks, their blobs, proofs and submission.
//!
//! The lander trusts the operator's own CometBFT and L1 nodes. The proof and the Inbox verify
//! every batch.

pub mod batch;
pub mod blob;
pub mod codec;
pub mod comet;
pub mod contracts;
pub mod error;
pub mod l1;
pub mod metrics;
pub mod proof;
pub mod raiko2;
pub mod remote_signer;
pub mod runner;
pub mod statement;
pub mod tx;
pub mod types;

pub use error::{LanderError, Result};
pub use proof::{DummyProofProvider, ProofError, ProofProvider};
pub use types::{LandingSnapshot, PreparedBatch};

#[cfg(test)]
pub(crate) mod test_utils;
