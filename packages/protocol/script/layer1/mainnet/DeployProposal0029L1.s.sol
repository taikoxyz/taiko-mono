// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { DeployProposal0029Vaults } from "script/shared/DeployProposal0029Vaults.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";

/// @title DeployProposal0029L1
/// @notice Deploys the six new Proposal0029 vault and token implementations on Ethereum.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0029L1 is DeployProposal0029Vaults {
    /// @notice Deploys and logs the release addresses with the selected Foundry signer.
    /// @return impls_ Deployments to record in _configuredVaultsL1().
    function run() external returns (Proposal0029.VaultImplementations memory impls_) {
        require(block.chainid == 1, WrongChain());
        impls_ = _deployCheckedVaults(
            L1.SHARED_RESOLVER,
            L1.QUOTA_MANAGER,
            L1.ERC20_VAULT,
            L1.ERC721_VAULT,
            L1.ERC1155_VAULT,
            L1.DAO_CONTROLLER,
            true // _restrictECDSA
        );
    }
}
