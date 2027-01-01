// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/src/Script.sol";
import "forge-std/src/console2.sol";

import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "@optimism/packages/contracts-bedrock/src/EAS/Common.sol";

import "src/shared/common/DefaultResolver.sol";

abstract contract BaseScript is Script {
    address public resolver = vm.envOr("RESOLVER", address(0));
    uint256 public deployerPrivateKey = vm.envOr("PRIVATE_KEY", uint256(0));

    modifier broadcast() {
        require(deployerPrivateKey != 0, "invalid private key");
        vm.startBroadcast(deployerPrivateKey);
        _;
        vm.stopBroadcast();
    }

    function deploy(
        bytes32 name,
        address impl,
        bytes memory data
    )
        internal
        returns (address proxy)
    {
        proxy = address(new ERC1967Proxy(impl, data));

        console2.log(">", string.concat("'", bytes32ToString(name), "'"));
        console2.log("       proxy   :", proxy);
        console2.log("       impl    :", impl);
        console2.log("       owner   :", OwnableUpgradeable(proxy).owner());
        console2.log("       chain id:", block.chainid);
        if (name != "" && resolver != address(0)) {
            console2.log("  registered at:", resolver);
            DefaultResolver(resolver).registerAddress(block.chainid, name, proxy);
        }
    }
}
