//! CometBFT wire types and certificate and body checks; they do not authorize the signing set.
/// Canonical protobuf decoding.
pub mod codec;
/// Lossless block, commit and evidence types.
pub mod native;
/// Checked validator sets.
pub mod validators;
/// Certificate, body and ancestry verification.
pub mod verify;

/// The app version headers commit and ABCI reports.
pub const APP_VERSION: u64 = 1;
