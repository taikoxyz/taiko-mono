#![cfg_attr(not(test), deny(missing_docs, clippy::missing_docs_in_private_items))]
//! Install a stopped EL datadir once: verify its state and code, install authenticated headers.

/// Datadir copy, auxiliary-data quarantine and provider checks.
mod dataset;
/// Authenticated header range and trust roots.
mod headers;
/// Offline MDBX snapshots and full scans.
mod offline;
/// Verification of accounts, storage and bytecode.
mod state;
/// Static-file and canonical index installation.
mod stores;

pub use dataset::{
    DatasetReport, install_dataset, install_dataset_with_scratch, runtime_genesis_hash,
};
pub use headers::{ElTrust, HeaderManifest, VerifiedHeaders};
pub use state::{ImportError, StateCounts};
pub use stores::install_headers;

#[cfg(test)]
mod tests;
