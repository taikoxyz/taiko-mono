// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL1Addrs } from "src/layer1/mainnet/LibL1Addrs.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";

/// @title DeployProposal0029L1
/// @notice Deploys the TaikoToken and BridgedERC20V2 implementations for Ethereum mainnet.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0029L1 is Script {
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @notice Deploys and checks both implementations, then logs the proposal addresses.
    function run() external {
        require(block.chainid == 1, WrongChain());

        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        require(privateKey != 0, "PRIVATE_KEY not set");

        vm.startBroadcast(privateKey);
        TaikoToken tokenImpl = new TaikoToken();
        BridgedERC20V2 template = new BridgedERC20V2(LibL1Addrs.ERC20_VAULT);
        vm.stopBroadcast();

        require(tokenImpl.proxiableUUID() == _IMPLEMENTATION_SLOT, InvalidTokenImplementation());
        require(template.erc20Vault() == LibL1Addrs.ERC20_VAULT, WrongVault());

        console2.log("TAIKO_TOKEN_NEW_IMPL_L1:", address(tokenImpl));
        console2.log("BRIDGED_ERC20_NEW_IMPL_L1:", address(template));
    }

    error WrongChain();
    error InvalidTokenImplementation();
    error WrongVault();
}
