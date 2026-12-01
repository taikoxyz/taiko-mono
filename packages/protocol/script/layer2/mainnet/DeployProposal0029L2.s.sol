// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL2Addrs } from "src/layer2/mainnet/LibL2Addrs.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";

/// @title DeployProposal0029L2
/// @notice Deploys the BridgedERC20V2 implementation for Taiko mainnet.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0029L2 is Script {
    /// @notice Deploys the implementation, checks its vault immutable, and logs its address.
    function run() external {
        require(block.chainid == 167_000, WrongChain());

        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        require(privateKey != 0, "PRIVATE_KEY not set");

        vm.startBroadcast(privateKey);
        BridgedERC20V2 template = new BridgedERC20V2(LibL2Addrs.ERC20_VAULT);
        vm.stopBroadcast();

        require(template.erc20Vault() == LibL2Addrs.ERC20_VAULT, WrongVault());

        console2.log("BRIDGED_ERC20_NEW_IMPL_L2:", address(template));
    }

    error WrongChain();
    error WrongVault();
}
