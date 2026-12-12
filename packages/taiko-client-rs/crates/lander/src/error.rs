//! Shared retry-versus-stop error classification.

/// A lander result, retaining operational context in errors.
pub type Result<T> = std::result::Result<T, LanderError>;

/// Why preparation or submission cannot proceed.
#[derive(Debug, thiserror::Error)]
pub enum LanderError {
    /// Invalid operator configuration, schema, or contract identity.
    #[error("invalid lander configuration: {0}")]
    Configuration(String),
    /// Invalid source data or an authenticated-chain contradiction.
    #[error("lander safety check failed: {0}")]
    Safety(String),
    /// History is absent or pruned at the specified height.
    #[error("unavailable lander history: {0}")]
    Unavailable(String),
    /// A temporary endpoint or finality condition; safe to retry.
    #[error("temporary lander failure: {0}")]
    Temporary(String),
    /// An authenticated block selects rules requiring a software upgrade before preparation.
    #[error("ruleset {rules} is unsupported; upgrade the lander to continue")]
    UnsupportedRuleset {
        /// Protocol ruleset selected by the block's authenticated anchor.
        rules: u64,
    },
    /// Data cannot be represented within the explicit configured limits.
    #[error("lander capacity exceeded: {0}")]
    Capacity(String),
    /// Comet RPC data is malformed or noncanonical.
    #[error("invalid lander encoding: {0}")]
    Encoding(String),
    /// A newer on-chain checkpoint made unbroadcast work obsolete.
    #[error("landing job became stale: {0}")]
    Stale(String),
    /// A transaction reverted without competing progress.
    #[error("landing transaction reverted: {0}")]
    Reverted(String),
    /// A prepared job failed its integrity recheck.
    #[error("lander journal failure: {0}")]
    Journal(String),
}

impl LanderError {
    /// Whether the runner may retry this condition with bounded backoff.
    pub const fn is_retryable(&self) -> bool {
        matches!(
            self,
            Self::Temporary(_) |
                Self::Unavailable(_) |
                Self::Stale(_) |
                Self::UnsupportedRuleset { .. }
        )
    }
}

/// Render only RPC failure categories and codes; raw errors can carry endpoint credentials.
pub(crate) fn sanitized_rpc_error(
    operation: &'static str,
    error: alloy::transports::TransportError,
) -> LanderError {
    use alloy::transports::{RpcError, TransportErrorKind};
    let reason = match error {
        RpcError::ErrorResp(payload) => format!("RPC error code {}", payload.code),
        RpcError::NullResp => "unexpected null response".into(),
        RpcError::UnsupportedFeature(_) => "unsupported RPC feature".into(),
        RpcError::LocalUsageError(_) => "local RPC usage failure".into(),
        RpcError::SerError(_) => "RPC request encoding failure".into(),
        RpcError::DeserError { .. } => "RPC response decoding failure".into(),
        RpcError::Transport(TransportErrorKind::HttpError(error)) => {
            format!("HTTP status {}", error.status)
        }
        RpcError::Transport(_) => "RPC transport failure".into(),
    };
    LanderError::Temporary(format!("{operation}: {reason}"))
}
