//! Shared retry-versus-stop error classification.

/// A lander result, retaining operational context in errors.
pub type Result<T> = std::result::Result<T, LanderError>;

/// Why preparation or submission cannot proceed.
#[derive(Debug, thiserror::Error)]
pub enum LanderError {
    /// Invalid operator configuration, schema, or contract identity.
    #[error("invalid lander configuration: {0}")]
    Configuration(String),
    /// The operator's own sources contradict each other, or a proof cannot land.
    #[error("lander safety check failed: {0}")]
    Safety(String),
    /// The Comet node does not serve a decided block.
    #[error("unavailable lander history: {0}")]
    Unavailable(String),
    /// A temporary endpoint or finality condition; safe to retry.
    #[error("temporary lander failure: {0}")]
    Temporary(String),
    /// The prover failed temporarily or missed the deadline.
    #[error("no proof yet: {0}")]
    Proof(String),
    /// The landing account cannot pay for the transaction.
    #[error("the landing account has insufficient funds")]
    InsufficientFunds,
    /// The landing was not confirmed for another reason.
    #[error("landing not confirmed: {0}")]
    Transaction(String),
    /// Blocks do not fit one landing or one proof.
    #[error("lander capacity exceeded: {0}")]
    Capacity(String),
    /// The batch's L1 reference or parent landing can no longer be used.
    #[error("landing job became stale: {0}")]
    Stale(String),
    /// A transaction reverted without competing progress.
    #[error("landing transaction reverted: {0}")]
    Reverted(String),
}

impl LanderError {
    /// Whether the runner may retry this condition with bounded backoff.
    pub const fn is_retryable(&self) -> bool {
        matches!(
            self,
            Self::Temporary(_) |
                Self::Proof(_) |
                Self::InsufficientFunds |
                Self::Transaction(_) |
                Self::Unavailable(_) |
                Self::Stale(_)
        )
    }
}

/// Include the underlying causes of transport failures. Callers must strip URLs first and
/// exclude protocol errors that can quote a response body.
pub(crate) fn transport_reason(error: &dyn std::error::Error) -> String {
    let mut text = error.to_string();
    let mut source = error.source();
    while let Some(cause) = source {
        text = format!("{text}: {cause}");
        source = cause.source();
    }
    text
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
