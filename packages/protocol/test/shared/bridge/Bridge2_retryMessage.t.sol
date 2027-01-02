// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

contract TestBridge2_retryMessage is TestBridge2Base {
    function test_bridge2_retryMessage_1()
        public
        dealEther(Alice)
        dealEther(Carol)
        assertSameTotalBalance
    {
        SwitchableTarget target = new SwitchableTarget();
        target.setToFail(true);

        IBridge.Message memory message = _l2ToL1Message(Alice, 2 ether);
        message.to = address(target);
        message.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, ("hello"));

        vm.prank(Carol);
        eBridge.processMessage(message, FAKE_PROOF);
        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);

        vm.expectRevert(Bridge.B_PERMISSION_DENIED.selector);
        vm.prank(Carol);
        eBridge.retryMessage(message, true);

        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Carol);
        eBridge.retryMessage(message, false);

        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Alice);
        eBridge.retryMessage(message, false);

        vm.prank(Alice);
        eBridge.retryMessage(message, true);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.FAILED);
    }
}
