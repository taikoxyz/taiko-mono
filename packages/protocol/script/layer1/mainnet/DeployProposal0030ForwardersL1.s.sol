// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import {
    Proposal0030Forwarders as Recorded
} from "script/layer1/proposals/Proposal0030Forwarders.sol";
import { DeployProposal0030Forwarders } from "script/shared/DeployProposal0030Forwarders.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";

/// @title DeployProposal0030ForwardersL1
/// @notice Deploys the three Proposal0030 `BridgedTokenForwarder`s on Ethereum.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0030ForwardersL1 is DeployProposal0030Forwarders {
    /// @notice Deploys and logs the forwarders with the selected Foundry signer.
    /// @return forwarders_ The three forwarders, at the `*_FORWARDER_L1` addresses.
    function run() external returns (Proposal0030Base.Forwarders memory forwarders_) {
        require(block.chainid == 1, WrongChain());
        forwarders_ = Proposal0030Base.Forwarders({
            erc20: Recorded.BRIDGED_ERC20_FORWARDER_L1,
            erc721: Recorded.BRIDGED_ERC721_FORWARDER_L1,
            erc1155: Recorded.BRIDGED_ERC1155_FORWARDER_L1
        });
        _deployCheckedForwarders(
            L1.SHARED_RESOLVER, L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT, forwarders_
        );
    }
}
