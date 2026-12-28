//! The external proof boundary: a dummy proof, or SGX and SP1 proofs from Raiko2
//! ([`crate::raiko2`]).

use alloy_primitives::Bytes;
use async_trait::async_trait;

use crate::types::PreparedBatch;

/// A proof backend's failure, separate from consensus or transport errors.
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ProofError {
    /// Backend was temporarily unable to produce the proof.
    #[error("proof backend temporarily unavailable: {0}")]
    Temporary(String),
    /// The request exceeds a proving limit. A shorter range may fit.
    #[error("proof request exceeds backend capacity: {0}")]
    ResourceLimit(String),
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
    /// Produce bytes for this exact batch; the provider cannot modify its statement or blobs.
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError>;
}

/// Explicit dummy mode: always emits one zero byte, with no cryptographic proof computation.
#[derive(Clone, Copy, Debug, Default)]
pub struct DummyProofProvider;

#[async_trait]
impl ProofProvider for DummyProofProvider {
    async fn prove(&self, _batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        Ok(Bytes::from_static(&[0]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::chain::batch;

    #[tokio::test]
    async fn dummy_proof_is_exactly_one_zero_byte() {
        assert_eq!(DummyProofProvider.prove(&batch().await).await.unwrap().as_ref(), &[0]);
    }
}
