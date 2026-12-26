// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import { DeployProposal0030Forwarders } from "script/shared/DeployProposal0030Forwarders.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";

/// @title DeployProposal0030ForwardersL1
/// @notice Deploys the three Proposal0030 `BridgedTokenForwarder`s on Ethereum.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0030ForwardersL1 is DeployProposal0030Forwarders {
    /// @notice Deploys and logs the forwarders with the selected Foundry signer.
    /// @return forwarders_ Deployments to record as the `*_FORWARDER_L1` constants.
    function run() external returns (Proposal0030Base.Forwarders memory forwarders_) {
        require(block.chainid == 1, WrongChain());
        forwarders_ = _deployCheckedForwarders(
            L1.SHARED_RESOLVER, L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT
        );
    }
}
