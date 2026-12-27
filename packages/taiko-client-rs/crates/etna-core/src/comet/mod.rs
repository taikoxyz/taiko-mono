//! CometBFT wire types and certificate and body checks; they do not authorize the signing set.
pub mod codec;
pub mod native;
pub mod validators;
pub mod verify;

/// The app version headers commit and ABCI reports.
pub const APP_VERSION: u64 = 1;
