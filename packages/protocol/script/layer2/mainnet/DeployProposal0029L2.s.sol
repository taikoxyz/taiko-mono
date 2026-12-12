// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { DeployProposal0029Vaults } from "script/shared/DeployProposal0029Vaults.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";

/// @title DeployProposal0029L2
/// @notice Deploys the six new Proposal0029 vault and token implementations on Taiko.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0029L2 is DeployProposal0029Vaults {
    /// @notice Deploys and logs the release addresses with the selected Foundry signer.
    /// @return impls_ Deployments to record in _configuredVaultsL2().
    function run() external returns (Proposal0029.VaultImplementations memory impls_) {
        require(block.chainid == 167_000, WrongChain());
        impls_ = _deployCheckedVaults(
            L2.SHARED_RESOLVER,
            address(0),
            L2.ERC20_VAULT,
            L2.ERC721_VAULT,
            L2.ERC1155_VAULT,
            L2.DELEGATE_CONTROLLER,
            false // _restrictECDSA
        );
    }
}
