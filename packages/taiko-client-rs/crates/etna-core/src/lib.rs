//! Portable Etna consensus primitives shared by nodes, the lander and the Raiko2 guests.
//!
//! The crate proves nothing about its inputs: callers authenticate them and compose these checks
//! with their own range and execution rules.

#![cfg_attr(not(test), no_std)]
#![cfg_attr(not(test), deny(missing_docs, clippy::missing_docs_in_private_items))]
extern crate alloc;
#[cfg(test)]
extern crate std;
/// CometBFT wire codecs, certificate and body-commitment checks.
pub mod comet;
/// The signing-set decision and validator updates.
pub mod committee;
/// Deployment and generation signing domain.
pub mod domain;
/// The block `extraData`.
pub mod extra_data;
/// The DAO fallback key set.
pub mod fallback;
/// Validated consensus identities and stock key JSON.
pub mod key;
/// Validated views of original raw L1 execution headers.
pub mod l1_header;
/// The `missBitmap` of a block's LastCommit.
pub mod miss;
/// Canonical deployment data and pure parameter validation.
pub mod params;
/// L2 staking contract storage layout.
pub mod staking;
#[cfg(test)]
mod test_utils;
/// Canonical genesis and generation origin records.
pub mod types;
/// Stock native validator protobuf and commitments.
pub mod validator;
/// CometBFT validator-state arithmetic and the app hash.
pub mod valstate;
