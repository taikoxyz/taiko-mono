// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Script, console2 } from "forge-std/src/Script.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";

/// @title DeployTaikoTokenUpgradeL1
/// @notice Deploys the TaikoToken implementation for Proposal0029 on Ethereum mainnet.
/// @custom:security-contact security@taiko.xyz
contract DeployTaikoTokenUpgradeL1 is Script {
    /// @notice Deploys the implementation and logs its address for the DAO proposal.
    function run() external {
        require(block.chainid == 1, WrongChain());

        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        require(privateKey != 0, "PRIVATE_KEY not set");

        vm.startBroadcast(privateKey);
        TaikoToken impl = new TaikoToken();
        vm.stopBroadcast();

        console2.log("TAIKO_TOKEN_NEW_IMPL_L1:", address(impl));
    }

    error WrongChain();
}
