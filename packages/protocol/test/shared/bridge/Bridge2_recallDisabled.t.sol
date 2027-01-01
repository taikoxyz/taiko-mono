// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

/// @dev The disabled fail-and-recall path across two real bridges. `TestBridge2Base` deploys
/// enabled bridges by default; this file deploys both of its bridges with the flag off.
contract TestBridge2_recallDisabled is TestBridge2Base {
    using stdStorage for StdStorage;

    SignalService internal tSignalService;
    Bridge internal taikoBridge;

    /// @dev Production configuration: fail-and-recall off.
    function getRecallEnabled() internal pure override returns (bool) {
        return false;
    }

    function setUpOnTaiko() internal override {
        tSignalService = deploySignalServiceWithoutProof(
            address(this), address(uint160(uint256(keccak256("REMOTE_SIGNAL_SERVICE_T")))), deployer
        );
        taikoBridge = deployBridge(
            address(
                new Bridge(
                    address(resolver), address(tSignalService), address(0), address(0), false
                )
            )
        );
        vm.deal(address(taikoBridge), 10_000 ether);
    }

    /// @dev A message already FAILED before the switch can be neither retried nor recalled.
    function test_recallMessage_RevertWhen_messageAlreadyFailedBeforeDisable()
        public
        dealEther(Bob)
    {
        IBridge.Message memory sent = _sendOneEther(Zachary, "");
        bytes32 hash = eBridge.hashMessage(sent);

        vm.chainId(taikoChainId);
        assertFalse(taikoBridge.recallEnabled());

        // The state a pre-switch `failMessage` left behind; no entry point can write it now.
        stdstore.target(address(taikoBridge)).sig("messageStatus(bytes32)").with_key(hash)
            .checked_write(uint256(IBridge.Status.FAILED));
        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.FAILED);

        // Retrying needs RETRIABLE.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        taikoBridge.retryMessage(sent, false);

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        taikoBridge.retryMessage(sent, true);

        // Delivering needs NEW.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        taikoBridge.processMessage(sent, FAKE_PROOF);

        // Re-failing hits the guard first.
        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        vm.prank(Bob);
        taikoBridge.failMessage(sent);

        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.FAILED);

        // On the source chain only the guard blocks the refund; the Ether stays in the bridge.
        vm.chainId(ethereumChainId);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        eBridge.recallMessage(sent, FAKE_PROOF);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    function test_retryMessage_failedDeliveryStaysRetriableUntilRetrySucceeds()
        public
        dealEther(Bob)
    {
        _checkRetryAfterFailedDelivery(false);
    }

    function test_retryMessage_lastAttemptSucceeds_marksDone() public dealEther(Bob) {
        _checkRetryAfterFailedDelivery(true);
    }

    /// @dev A failed delivery stays RETRIABLE: it can be neither failed nor recalled. Once the target
    /// works, a retry delivers it, as the last attempt or not.
    function _checkRetryAfterFailedDelivery(bool _isLastAttempt) private {
        SwitchableTarget target = new SwitchableTarget();
        target.setToFail(true);

        IBridge.Message memory sent = _sendOneEther(
            address(target), abi.encodeCall(IMessageInvocable.onMessageInvocation, (""))
        );
        bytes32 hash = eBridge.hashMessage(sent);

        vm.chainId(taikoChainId);

        // The invocation reverts: RETRIABLE.
        vm.prank(Bob);
        (IBridge.Status status, IBridge.StatusReason reason) =
            taikoBridge.processMessage(sent, FAKE_PROOF);
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_FAILED);
        assertEq(address(target).balance, 0);

        // Cannot be marked FAILED...
        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        vm.prank(Bob);
        taikoBridge.failMessage(sent);

        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);
        assertFalse(
            tSignalService.isSignalSent(
                address(taikoBridge), taikoBridge.signalForFailedMessage(hash)
            )
        );

        // ...and a failing last attempt reverts like any failing retry.
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Bob);
        taikoBridge.retryMessage(sent, false);

        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Bob);
        taikoBridge.retryMessage(sent, true);

        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);
        assertFalse(
            tSignalService.isSignalSent(
                address(taikoBridge), taikoBridge.signalForFailedMessage(hash)
            )
        );

        // A working target lets the retry deliver.
        target.setToFail(false);
        vm.prank(Bob);
        taikoBridge.retryMessage(sent, _isLastAttempt);

        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(address(target).balance, 1 ether);

        // The source-chain recall stays blocked.
        vm.chainId(ethereumChainId);
        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        eBridge.recallMessage(sent, FAKE_PROOF);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
    }

    /// @dev Sends 1 ether from Bob to Taiko with gas limit 0, so only Bob can process it.
    function _sendOneEther(
        address _to,
        bytes memory _data
    )
        private
        returns (IBridge.Message memory sent_)
    {
        IBridge.Message memory message = _l1ToL2Message(Bob, 1 ether);
        message.to = _to;
        message.data = _data;

        vm.prank(Bob);
        (, sent_) = eBridge.sendMessage{ value: 1 ether }(message);
    }
}
