// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/src/Test.sol";
import "src/layer1/preconf/libs/LibPreconfUtils.sol";
import { MockBeaconBlockRoot } from "test/layer1/preconf/mocks/MockBeaconBlockRoot.sol";

contract TestLibPreconfUtils is Test {
    function test_getBeaconBlockRootAtOrAfter() public {
        bytes32 root = LibPreconfUtils.getBeaconBlockRootAtOrAfter(block.timestamp);
        assertEq(root, bytes32(0));

        vm.etch(
            LibPreconfConstants.BEACON_BLOCK_ROOT_CONTRACT, address(new MockBeaconBlockRoot()).code
        );

        vm.warp(block.timestamp + 48);
        assertEq(block.timestamp, 49);

        // The mock returns the queried timestamp: the root of a slot is stored in the next slot.
        root = LibPreconfUtils.getBeaconBlockRootAtOrAfter(20);
        assertEq(root, bytes32(uint256(32)));

        root = LibPreconfUtils.getBeaconBlockRootAtOrAfter(37);
        assertEq(root, bytes32(uint256(49)));

        root = LibPreconfUtils.getBeaconBlockRootAtOrAfter(38);
        assertEq(root, 0);
    }
}
