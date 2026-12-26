//! Error types for Shasta protocol operations.

use std::result::Result as StdResult;
use thiserror::Error;

/// Result type alias for protocol operations
pub type Result<T> = StdResult<T, ProtocolError>;

/// Error types for Shasta protocol operations
#[derive(Debug, Error)]
pub enum ProtocolError {
    /// Compression error
    #[error("compression error: {0}")]
    Compression(String),

    /// Invalid payload format
    #[error("invalid payload format: {0}")]
    InvalidPayload(String),
}

/// Result type alias for fork configuration lookups.
pub type ForkConfigResult<T> = StdResult<T, ForkConfigError>;

/// Errors returned when resolving fork activation metadata.
#[derive(Debug, Error)]
pub enum ForkConfigError {
    /// Chain ID is not recognised.
    #[error("unsupported chain id {0} for fork configuration")]
    UnsupportedChainId(u64),
    /// The fork activation does not have a timestamp.
    #[error("unsupported fork activation condition")]
    UnsupportedActivation,
}
