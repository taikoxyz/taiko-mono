// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import {
    Proposal0030Forwarders as Recorded
} from "script/layer1/proposals/Proposal0030Forwarders.sol";
import { DeployProposal0030Forwarders } from "script/shared/DeployProposal0030Forwarders.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";

/// @title DeployProposal0030ForwardersL2
/// @notice Deploys the three Proposal0030 `BridgedTokenForwarder`s on Taiko.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0030ForwardersL2 is DeployProposal0030Forwarders {
    /// @notice Deploys and logs the forwarders with the selected Foundry signer.
    /// @return forwarders_ The three forwarders, at the `*_FORWARDER_L2` addresses.
    function run() external returns (Proposal0030Base.Forwarders memory forwarders_) {
        require(block.chainid == 167_000, WrongChain());
        forwarders_ = Proposal0030Base.Forwarders({
            erc20: Recorded.BRIDGED_ERC20_FORWARDER_L2,
            erc721: Recorded.BRIDGED_ERC721_FORWARDER_L2,
            erc1155: Recorded.BRIDGED_ERC1155_FORWARDER_L2
        });
        _deployCheckedForwarders(
            L2.SHARED_RESOLVER, L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT, forwarders_
        );
    }
}
