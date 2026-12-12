// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

contract ProbeForwarder is BridgedERC20BeaconTestBase {
    BridgedERC20V2 legacy;
    BridgedERC20V2 fresh;

    function setUp() public override {
        super.setUp();
        vm.chainId(taikoChainId);
        address legacyImpl = address(new BridgedERC20V2(address(tVault)));
        legacy = BridgedERC20V2(_deployLegacyBridgedToken(eTokenA, legacyImpl));
        BridgedTokenForwarder fwd = new BridgedTokenForwarder(address(tVault));
        vm.prank(deployer);
        legacy.upgradeTo(address(fwd));
        _bridgeIn(eTokenA, Alice, Alice, 100 ether);
        fresh = BridgedERC20V2(_bridgeIn(eTokenB, Alice, Alice, 100 ether));
    }

    function test_probe_coldForwarded() public {
        bytes memory data = abi.encodeCall(legacy.supportsInterface, (bytes4(0x01ffc9a7)));
        address token = address(legacy);
        uint256 g = gasleft();
        (bool ok,) = token.staticcall{ gas: 30_000 }(data);
        g -= gasleft();
        console2.log("forwarded supportsInterface cold", ok, g);
    }

    function test_probe_coldBeacon() public {
        bytes memory data = abi.encodeCall(legacy.supportsInterface, (bytes4(0x01ffc9a7)));
        address token = address(fresh);
        uint256 g = gasleft();
        (bool ok,) = token.staticcall{ gas: 30_000 }(data);
        g -= gasleft();
        console2.log("beacon supportsInterface cold", ok, g);
    }

    function test_probe_snapshotRevert() public {
        bytes memory data = abi.encodeCall(legacy.supportsInterface, (bytes4(0x01ffc9a7)));
        address token = address(legacy);
        address token2 = address(fresh);
        uint256 s = vm.snapshotState();
        uint256 g = gasleft();
        (bool ok,) = token.staticcall{ gas: 30_000 }(data);
        g -= gasleft();
        console2.log("forwarded supportsInterface cold", ok, g);
        vm.revertToState(s);
        g = gasleft();
        (ok,) = token2.staticcall{ gas: 30_000 }(data);
        g -= gasleft();
        console2.log("beacon supportsInterface after revert", ok, g);
        g = gasleft();
        (ok,) = token.staticcall{ gas: 30_000 }(data);
        g -= gasleft();
        console2.log("forwarded supportsInterface warm", ok, g);
    }
}
