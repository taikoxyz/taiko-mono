// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

contract TestBridge2_receive is TestBridge2Base {
    function getPauser() internal view override returns (address) {
        return Alice;
    }

    function test_bridge2_receive_pauser_funds_via_call()
        public
        transactBy(Alice)
        assertSameTotalBalance
    {
        uint256 bridgeBalanceBefore = address(eBridge).balance;

        (bool ok,) = address(eBridge).call{ value: 0 }("");
        assertTrue(ok);

        (ok,) = address(eBridge).call{ value: 1 ether }("");
        assertTrue(ok);
        assertEq(address(eBridge).balance, bridgeBalanceBefore + 1 ether);
    }

    function test_bridge2_receive_RevertWhen_sender_is_not_pauser()
        public
        transactBy(Bob)
        assertSameTotalBalance
    {
        // Bob is not the pauser, so a plain Ether transfer must be rejected.
        (bool ok, bytes memory ret) = address(eBridge).call{ value: 1 ether }("");

        assertFalse(ok);
        assertEq(bytes4(ret), Bridge.B_PERMISSION_DENIED.selector);
    }
}
