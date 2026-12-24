//! Landing transactions sent through the base transaction manager.

use std::{io::Read, path::Path, sync::Arc};

use alloy::{
    network::EthereumWallet,
    signers::local::PrivateKeySigner,
    sol_types::{SolCall, SolError},
};
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::RootProvider;
use async_trait::async_trait;
use base_tx_manager::{SimpleTxManager, TxCandidate, TxManager, TxManagerError};

use crate::{
    contracts::{AlreadySettled, IEtnaInbox::landCall, MissingParentLanding},
    error::{LanderError, Result},
    metrics::LanderMetrics,
    types::PreparedBatch,
};

pub use base_tx_manager::TxManagerConfig;

/// V1 `land(input, leaves, proof)` calldata.
pub fn land_calldata(batch: &PreparedBatch, proof: &Bytes) -> Vec<u8> {
    landCall { _input: batch.input.clone(), _leaves: batch.leaves.clone(), _proof: proof.clone() }
        .abi_encode()
}

/// A landing transaction's receipt in its first block.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LandingReceipt {
    /// The mined transaction hash.
    pub transaction_hash: B256,
    /// Number of the block containing the receipt.
    pub block_number: u64,
    /// Whether execution succeeded rather than reverted.
    pub success: bool,
    /// Wei the transaction paid on L1 for its gas and its blobs.
    pub fee: u128,
}

/// Sends one landing and waits until it is mined; only fees and the nonce are the sender's choice.
#[async_trait]
pub trait LandingSender: Send + Sync {
    /// The signing account.
    fn sender(&self) -> Address;
    /// Sends the landing with the batch's blobs and waits for its receipt. A reverting gas
    /// estimation is [`LanderError::Reverted`], except `AlreadySettled()` and a revert with empty
    /// data, which are [`LanderError::Transaction`], and `MissingParentLanding()`, which is
    /// [`LanderError::Stale`].
    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt>;
}

/// Lands through a fresh transaction manager per landing, so each starts from the latest nonce;
/// a reused manager could keep a stale nonce past a reorg. The manager returns at the first
/// confirmation; a landing that a reorg drops is built again.
pub struct TxSender {
    /// L1 provider.
    provider: RootProvider,
    /// The landing account.
    signer: PrivateKeySigner,
    /// Fee, resubmission and send-deadline policy.
    config: TxManagerConfig,
    /// L1 chain id the manager checks against the provider.
    chain_id: u64,
}

impl TxSender {
    /// Checks the configuration and the provider's chain id up front.
    pub async fn new(
        provider: RootProvider,
        signer: PrivateKeySigner,
        config: TxManagerConfig,
        chain_id: u64,
    ) -> Result<Self> {
        let sender = Self {
            provider,
            signer,
            config: TxManagerConfig { num_confirmations: 1, ..config },
            chain_id,
        };
        sender.manager().await?;
        Ok(sender)
    }

    /// A fresh manager, which reads the nonce from L1 at its first send.
    async fn manager(&self) -> Result<SimpleTxManager<RootProvider>> {
        SimpleTxManager::from_wallet(
            self.provider.clone(),
            EthereumWallet::from(self.signer.clone()),
            self.config.clone(),
            self.chain_id,
            Arc::new(LanderMetrics),
        )
        .await
        .map_err(tx_error)
    }
}

#[async_trait]
impl LandingSender for TxSender {
    /// The signing key's address.
    fn sender(&self) -> Address {
        self.signer.address()
    }

    /// Sends `land` through base-tx-manager, which estimates gas on the pending block.
    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        let candidate = TxCandidate {
            tx_data: land_calldata(batch, proof).into(),
            blobs: batch.blobs.sidecar.blobs.iter().map(|blob| Box::new(*blob)).collect(),
            to: Some(batch.snapshot.inbox),
            // Zero lets the manager estimate the limit.
            gas_limit: 0,
            value: U256::ZERO,
        };
        let receipt = self.manager().await?.send(candidate).await.map_err(tx_error)?;
        let gas_fee = u128::from(receipt.gas_used) * receipt.effective_gas_price;
        let blob_fee = u128::from(receipt.blob_gas_used.unwrap_or_default()) *
            receipt.blob_gas_price.unwrap_or_default();
        Ok(LandingReceipt {
            transaction_hash: receipt.transaction_hash,
            block_number: receipt.block_number.unwrap_or_default(),
            success: receipt.status(),
            fee: gas_fee + blob_fee,
        })
    }
}

/// Reads a bounded hex key file; errors never render the key bytes.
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

/// Classifies a manager failure. RPC errors are not rendered: they can echo endpoint credentials.
pub(crate) fn tx_error(error: TxManagerError) -> LanderError {
    match error {
        // Estimation runs on the pending block, so a pending landing that covers the batch
        // reverts it while the latest checkpoint has not moved.
        TxManagerError::ExecutionReverted { data: Some(ref data), .. }
            if data[..] == AlreadySettled::SELECTOR =>
        {
            LanderError::Transaction("a pending landing already covers the batch".into())
        }
        TxManagerError::ExecutionReverted { data: Some(ref data), .. }
            if data[..] == MissingParentLanding::SELECTOR =>
        {
            LanderError::Stale("a reorg dropped the landing at the batch's parent".into())
        }
        // The Inbox's own checks revert with data. geth estimates with no more gas than the balance
        // can pay for, and `land` reverts without data when a call in it runs out of gas.
        TxManagerError::ExecutionReverted { data: Some(ref data), .. } if data.is_empty() => {
            LanderError::Transaction(
                "gas estimation reverted without data; check the landing account's balance".into(),
            )
        }
        TxManagerError::ExecutionReverted { .. } => {
            LanderError::Reverted(format!("gas estimation rejected land: {error}"))
        }
        TxManagerError::Sign(_) |
        TxManagerError::InvalidConfig(_) |
        TxManagerError::InvalidSafeAbortNonceTooLowCount |
        TxManagerError::Unsupported(_) => {
            LanderError::Configuration(format!("transaction manager: {error}"))
        }
        TxManagerError::InsufficientFunds => LanderError::InsufficientFunds,
        TxManagerError::Rpc(_) => LanderError::Temporary("transaction manager RPC failure".into()),
        error => LanderError::Transaction(format!("transaction manager: {error}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::chain::batch;

    #[tokio::test]
    async fn calldata_binds_the_job_input_leaves_and_proof() {
        let batch = batch().await;
        let proof = Bytes::from_static(&[0]);
        let call = landCall::abi_decode(&land_calldata(&batch, &proof)).unwrap();
        assert_eq!(call._input, batch.input);
        assert_eq!(call._leaves, batch.leaves);
        assert_eq!(call._proof, proof);
    }

    #[test]
    fn errors_are_classified_without_rendering_rpc_messages() {
        let secret = "https://alice:password@example.invalid/?api_key=secret";
        let error = tx_error(TxManagerError::Rpc(secret.into()));
        assert!(matches!(error, LanderError::Temporary(_)));
        assert!(!error.to_string().contains("secret"));
        for data in [None, Some(Bytes::from_static(&[1, 2, 3, 4]))] {
            assert!(matches!(
                tx_error(TxManagerError::ExecutionReverted { reason: None, data }),
                LanderError::Reverted(_)
            ));
        }
        assert!(matches!(
            tx_error(TxManagerError::Sign("bad key".into())),
            LanderError::Configuration(_)
        ));
        assert!(matches!(
            tx_error(TxManagerError::InsufficientFunds),
            LanderError::InsufficientFunds
        ));
        for unconfirmed in [
            TxManagerError::ExecutionReverted { reason: None, data: Some(Bytes::new()) },
            TxManagerError::NonceTooLow,
            TxManagerError::MempoolDeadlineExpired,
            TxManagerError::FeeLimitExceeded { fee: 2, ceiling: 1 },
        ] {
            assert!(matches!(tx_error(unconfirmed), LanderError::Transaction(_)));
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
