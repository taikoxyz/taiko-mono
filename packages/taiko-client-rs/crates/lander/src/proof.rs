//! The external proof boundary: a dummy proof, or Raiko2 SGX proofs ([`crate::raiko2`]).

use crate::types::PreparedBatch;
use alloy_primitives::Bytes;
use async_trait::async_trait;
use serde::Serialize;

/// Immutable prepared inputs passed to a proof backend.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ProofRequest {
    /// Batch and statement bound before any provider invocation.
    pub batch: PreparedBatch,
}

/// A proof backend's failure, separate from consensus or transport errors.
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ProofError {
    /// Backend was temporarily unable to produce the proof.
    #[error("proof backend temporarily unavailable: {0}")]
    Temporary(String),
    /// The request exceeds a proving limit. A shorter range may fit.
    #[error("proof request exceeds backend capacity")]
    ResourceLimit,
    /// Backend permanently rejected the immutable request.
    #[error("proof backend rejected request: {0}")]
    Rejected(String),
    /// Backend cancelled this exact request for good; only a different request can be proved.
    #[error("proof backend cancelled request: {0}")]
    Cancelled(String),
}

/// Asynchronous boundary that a real prover can implement without changing landing public inputs.
#[async_trait]
pub trait ProofProvider: Send + Sync {
    /// Produce bytes for this exact request; the provider cannot modify its statement or blobs.
    async fn prove(&self, request: &ProofRequest) -> std::result::Result<Bytes, ProofError>;
}

/// Explicit dummy mode: always emits one zero byte, with no cryptographic proof computation.
#[derive(Clone, Copy, Debug, Default)]
pub struct DummyProofProvider;

#[async_trait]
impl ProofProvider for DummyProofProvider {
    async fn prove(&self, _request: &ProofRequest) -> std::result::Result<Bytes, ProofError> {
        Ok(Bytes::from_static(&[0]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::protocol::request;

    #[tokio::test]
    async fn dummy_proof_is_exactly_one_zero_byte_through_trait() {
        let provider: &dyn ProofProvider = &DummyProofProvider;
        let proof = provider.prove(&request()).await.unwrap();
        assert_eq!(proof.as_ref(), &[0]);
        assert_eq!(format!("{proof}"), "0x00");
    }

    struct Reject;
    #[async_trait]
    impl ProofProvider for Reject {
        async fn prove(&self, _request: &ProofRequest) -> Result<Bytes, ProofError> {
            Err(ProofError::Rejected("bad witness".into()))
        }
    }

    #[tokio::test]
    async fn alternative_backend_error_survives_trait_boundary() {
        let provider: &dyn ProofProvider = &Reject;
        assert_eq!(
            provider.prove(&request()).await,
            Err(ProofError::Rejected("bad witness".into()))
        );
    }
}
