// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

contract TestBridgePauser is TestBridge2Base {
    function getPauser() internal view override returns (address) {
        return Alice;
    }

    function test_bridge_pause_byDesignatedPauser() public {
        vm.prank(Alice);
        eBridge.pause();
        assertTrue(eBridge.paused());

        vm.prank(Alice);
        eBridge.unpause();
        assertFalse(eBridge.paused());
    }

    function test_bridge_pause_byOwner_stillWorks() public {
        // Bob did not deploy the bridge, so only `init` can have made him its owner.
        bytes memory init = abi.encodeCall(Bridge.init, (Bob));
        Bridge bridge = Bridge(payable(deploy("", eBridge.impl(), init)));

        vm.prank(Bob);
        bridge.pause();
        assertTrue(bridge.paused());

        vm.prank(Bob);
        bridge.unpause();
        assertFalse(bridge.paused());
    }

    function test_bridge_pause_RevertWhen_notOwnerOrPauser() public {
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        eBridge.pause();
    }

    function test_bridge_pause_RevertWhen_zeroPauser_nonOwner() public {
        Bridge impl =
            new Bridge(address(resolver), address(eSignalService), address(0), address(0), true);
        vm.prank(deployer);
        eBridge.upgradeTo(address(impl));

        vm.prank(Alice);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        eBridge.pause();
    }

    function test_bridge_pause_blocksMessageProcessing() public {
        // A message whose fields satisfy the modifiers guarding each entry point, so that
        // execution reaches the `whenNotPaused` check instead of reverting earlier.
        IBridge.Message memory message;
        message.srcOwner = Alice;
        message.destOwner = Bob;
        message.to = Carol;
        message.srcChainId = ethereumChainId;
        message.destChainId = taikoChainId;

        vm.prank(Alice);
        eBridge.pause();
        assertTrue(eBridge.paused());

        // While paused, the Bridge must reject sending, processing and recalling messages.
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        eBridge.sendMessage(message);

        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        eBridge.processMessage(message, "");

        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        eBridge.recallMessage(message, "");
    }
}
