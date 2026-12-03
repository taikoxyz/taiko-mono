//! Landing transactions sent through the base transaction manager, as the Unzen proposer did.

use std::{io::Read, path::Path, sync::Arc};

use alloy::{network::EthereumWallet, signers::local::PrivateKeySigner, sol_types::SolCall};
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::RootProvider;
use async_trait::async_trait;
use base_tx_manager::{
    NoopTxMetrics, SimpleTxManager, TxCandidate, TxManager, TxManagerConfig, TxManagerError,
};

use crate::{
    contracts::IEtnaInbox::landCall,
    error::{LanderError, Result},
    types::PreparedBatch,
};

/// Exact three-argument V1 land calldata for the immutable public inputs and proof.
pub fn land_calldata(batch: &PreparedBatch, proof: &Bytes) -> Vec<u8> {
    landCall { _input: batch.input.clone(), _leaves: batch.leaves.clone(), _proof: proof.clone() }
        .abi_encode()
}

/// A landing transaction's receipt at the configured confirmation depth.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LandingReceipt {
    /// The mined transaction hash.
    pub transaction_hash: B256,
    /// Number of the block containing the receipt.
    pub block_number: u64,
    /// Whether execution succeeded rather than reverted.
    pub success: bool,
}

/// Sends one landing and waits for its receipt. The calldata and blobs are the job's own: only
/// fees and the nonce are chosen by the sender (BATCH-6.3-13).
#[async_trait]
pub trait LandingSender: Send + Sync {
    /// The signing account.
    fn sender(&self) -> Address;
    /// Send `land(input, leaves, proof)` with the batch's original blobs and wait for its receipt.
    /// A gas estimation that executes and reverts is [`LanderError::Reverted`].
    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt>;
}

#[async_trait]
impl LandingSender for SimpleTxManager<RootProvider> {
    fn sender(&self) -> Address {
        self.sender_address()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        let candidate = TxCandidate {
            tx_data: land_calldata(batch, proof).into(),
            blobs: batch.blobs.sidecar.blobs().iter().map(|blob| Box::new(*blob)).collect(),
            to: Some(batch.snapshot.inbox),
            // Zero lets the manager estimate the limit.
            gas_limit: 0,
            value: U256::ZERO,
        };
        let receipt = self.send(candidate).await.map_err(tx_error)?;
        Ok(LandingReceipt {
            transaction_hash: receipt.transaction_hash,
            block_number: receipt.block_number.unwrap_or_default(),
            success: receipt.status(),
        })
    }
}

/// Build the transaction manager on the L1 provider; it checks `chain_id` against the provider.
pub async fn tx_manager(
    provider: RootProvider,
    signer: PrivateKeySigner,
    config: TxManagerConfig,
    chain_id: u64,
) -> Result<SimpleTxManager<RootProvider>> {
    SimpleTxManager::from_wallet(
        provider,
        EthereumWallet::from(signer),
        config,
        chain_id,
        Arc::new(NoopTxMetrics),
    )
    .await
    .map_err(tx_error)
}

/// Read a bounded hex key file; parser failures never render the key bytes.
pub fn signer_from_file(path: &Path) -> Result<PrivateKeySigner> {
    let file = std::fs::File::open(path)
        .map_err(|e| LanderError::Configuration(format!("cannot read signing key file: {e}")))?;
    let mut text = String::new();
    file.take(257).read_to_string(&mut text).map_err(|_| {
        LanderError::Configuration("signing key file must contain UTF-8 hex".into())
    })?;
    if text.len() > 256 {
        return Err(LanderError::Configuration("signing key file is too large".into()));
    }
    text.trim()
        .parse()
        .map_err(|_| LanderError::Configuration("invalid hex signing key file".into()))
}

/// Classify a manager failure. Raw RPC messages can echo endpoint credentials, so they are never
/// rendered.
fn tx_error(error: TxManagerError) -> LanderError {
    match error {
        TxManagerError::ExecutionReverted { .. } => {
            LanderError::Reverted(format!("gas estimation rejected land: {error}"))
        }
        TxManagerError::Sign(_) |
        TxManagerError::InvalidConfig(_) |
        TxManagerError::InvalidSafeAbortNonceTooLowCount |
        TxManagerError::Unsupported(_) => {
            LanderError::Configuration(format!("transaction manager: {error}"))
        }
        TxManagerError::Rpc(_) => LanderError::Temporary("transaction manager RPC failure".into()),
        error => LanderError::Temporary(format!("transaction manager: {error}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::runtime::request;

    #[test]
    fn calldata_binds_the_job_input_leaves_and_proof() {
        let request = request();
        let proof = Bytes::from_static(&[0]);
        let call = landCall::abi_decode(&land_calldata(&request.batch, &proof)).unwrap();
        assert_eq!(call._input, request.batch.input);
        assert_eq!(call._leaves, request.batch.leaves);
        assert_eq!(call._proof, proof);
    }

    #[test]
    fn errors_are_classified_without_rendering_rpc_messages() {
        let secret = "https://alice:password@example.invalid/?api_key=secret";
        let error = tx_error(TxManagerError::Rpc(secret.into()));
        assert!(error.is_retryable());
        assert!(!error.to_string().contains("secret"));
        assert!(matches!(
            tx_error(TxManagerError::ExecutionReverted { reason: None, data: None }),
            LanderError::Reverted(_)
        ));
        assert!(matches!(
            tx_error(TxManagerError::Sign("bad key".into())),
            LanderError::Configuration(_)
        ));
        for retryable in [
            TxManagerError::NonceTooLow,
            TxManagerError::InsufficientFunds,
            TxManagerError::MempoolDeadlineExpired,
            TxManagerError::FeeLimitExceeded { fee: 2, ceiling: 1 },
        ] {
            assert!(tx_error(retryable).is_retryable());
        }
    }

    #[test]
    fn signer_errors_never_render_secret_key_material() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let invalid = "private-key-material-must-never-appear";
        std::fs::write(file.path(), invalid).unwrap();
        let error = signer_from_file(file.path()).unwrap_err().to_string();
        assert!(!error.contains(invalid));
        std::fs::write(file.path(), "a".repeat(257)).unwrap();
        assert!(signer_from_file(file.path()).is_err());
    }
}
