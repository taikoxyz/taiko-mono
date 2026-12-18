//! The complete Unzen driver's finalized handoff of the last Unzen block, the L2 SignalService
//! proxy whose implementation slot authenticates the switch and the L1 SignalService checkpoint
//! that holds S's state root (SYNC-9-5a).

use alloy_primitives::{Address, B256, aliases::U48, b256};
use alloy_sol_types::SolCall;

use crate::l1::{L1Error, L1Source};

alloy_sol_types::sol! {
    /// The Inbox's L1 SignalService.
    function signalService() external view returns (address);

    /// The L1 SignalService's checkpoint read, which holds the Unzen state root at S.
    interface ISwitchCheckpointStore {
        /// Unzen's settled execution checkpoint.
        struct Checkpoint {
            /// Settled execution height.
            uint48 blockNumber;
            /// Always zero from the root-only SignalService; never read.
            bytes32 blockHash;
            /// Settled execution state root.
            bytes32 stateRoot;
        }
        /// Read the checkpoint at exactly the requested height.
        function getCheckpoint(uint48 blockNumber) external view returns (Checkpoint memory);
    }
}

/// Why the L1 SignalService checkpoint at S could not be read.
#[derive(Debug, thiserror::Error)]
pub enum StartCheckpointError {
    /// An L1 call failed. The SignalService reverts for a missing checkpoint.
    #[error(transparent)]
    L1(#[from] L1Error),
    /// The Inbox's `signalService()` answer is malformed or zero.
    #[error("invalid or zero Inbox SignalService")]
    InvalidSignalService,
    /// The SignalService's answer does not decode as a checkpoint.
    #[error("invalid SignalService checkpoint ABI response")]
    InvalidCheckpoint,
}

/// The L1 SignalService checkpoint at `start_height`, read through `inbox`'s `signalService()` at
/// the canonical L1 block `l1_hash`. The caller compares its height and state root with S.
pub async fn start_checkpoint<L: L1Source + ?Sized>(
    l1: &L,
    inbox: Address,
    start_height: u64,
    l1_hash: B256,
) -> Result<ISwitchCheckpointStore::Checkpoint, StartCheckpointError> {
    let bytes = l1.call_at(inbox, signalServiceCall {}.abi_encode().into(), l1_hash).await?;
    let signal_service = signalServiceCall::abi_decode_returns(&bytes)
        .ok()
        .filter(|address| !address.is_zero())
        .ok_or(StartCheckpointError::InvalidSignalService)?;
    let call = ISwitchCheckpointStore::getCheckpointCall { blockNumber: U48::from(start_height) };
    let bytes = l1.call_at(signal_service, call.abi_encode().into(), l1_hash).await?;
    ISwitchCheckpointStore::getCheckpointCall::abi_decode_returns(&bytes)
        .map_err(|_| StartCheckpointError::InvalidCheckpoint)
}

/// EIP-1967 implementation storage key: keccak256("eip1967.proxy.implementation") - 1.
pub(crate) const IMPLEMENTATION_SLOT: B256 =
    b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");

/// The L2 SignalService proxy predeploy, e.g. `0x1670000000000000000000000000000000000005`.
pub fn l2_signal_service_address(l2_chain_id: u64) -> Address {
    let prefix = l2_chain_id.to_string();
    format!("0x{prefix}{}5", "0".repeat(39 - prefix.len()))
        .parse()
        .expect("a u64 chain id leaves room for the predeploy suffix")
}

/// The last Unzen block the complete driver derived from the node's own finalized L1.
///
/// An in-process attestation, never peer or operator input: the producer must have closed
/// proposals at the Etna cutoff and executed all of them first. ABCI still checks it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwitchGenesis {
    /// Own finalized L1 block that established proposal closure.
    pub l1_number: u64,
    /// Canonical hash of that same finalized L1 observation.
    pub l1_hash: B256,
    /// Last fully derived Unzen execution height, which must equal the Etna start S.
    pub height: u64,
    /// Hash of that last fully derived Unzen block, which must equal ELHash(S).
    pub hash: B256,
}

#[cfg(test)]
mod tests {
    use alloy_primitives::address;

    use super::*;

    #[test]
    fn l2_signal_service_address_matches_the_deployed_proxies() {
        assert_eq!(
            l2_signal_service_address(167_000),
            address!("0x1670000000000000000000000000000000000005")
        );
        assert_eq!(
            l2_signal_service_address(167_013),
            address!("0x1670130000000000000000000000000000000005")
        );
    }
}
