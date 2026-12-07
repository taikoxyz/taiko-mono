// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

/// @dev A message recipient the test configures: whether it rejects the invocation, and what it
/// answers to `inNonReentrant()`, the view the bridge asks after a failed relayed invocation.
contract LockReportingRecipient is IMessageInvocable {
    bool public shouldRevert;
    bool public locked;
    uint256 public invocations;

    function setShouldRevert(bool _shouldRevert) external {
        shouldRevert = _shouldRevert;
    }

    function setLocked(bool _locked) external {
        locked = _locked;
    }

    function onMessageInvocation(bytes calldata) external payable {
        if (shouldRevert) revert INVOCATION_REJECTED();
        ++invocations;
    }

    function inNonReentrant() external view returns (bool) {
        return locked;
    }

    error INVOCATION_REJECTED();
}

/// @dev A message recipient that rejects every invocation.
abstract contract RejectingRecipient is IMessageInvocable {
    function onMessageInvocation(bytes calldata) external payable {
        revert INVOCATION_REJECTED();
    }

    error INVOCATION_REJECTED();
}

/// @dev Has neither `inNonReentrant()` nor a fallback, so asking it for its lock reverts.
contract RejectingRecipient_WithoutLockView is RejectingRecipient { }

/// @dev Answers `inNonReentrant()` with a 32-byte word that is not a bool: 2, the raw value
/// EssentialContract keeps in its lock slot while the lock is held.
contract RejectingRecipient_NonBoolLockView is RejectingRecipient {
    function inNonReentrant() external pure returns (uint256) {
        return 2;
    }
}

/// @dev Its `inNonReentrant()` burns all the gas it is given. It would answer true if it ever
/// got to the end, so it only counts as not locked because the gas runs out first.
contract RejectingRecipient_SpinningLockView is RejectingRecipient {
    function inNonReentrant() external view returns (bool) {
        while (gasleft() != 0) { }
        return true;
    }
}

/// @dev Reads the lock of the harness that calls it back.
contract LockObserver {
    bool public lockedDuringCallback;

    function observe() external {
        lockedDuringCallback = NonReentrantHarness(msg.sender).inNonReentrant();
    }
}

/// @dev The smallest contract built on EssentialContract that has a non-reentrant function.
contract NonReentrantHarness is EssentialContract {
    function enter(LockObserver _observer) external nonReentrant {
        _observer.observe();
    }
}

/// @dev Regression tests for the lock check in `Bridge.processMessage`: when a relayed invocation
/// fails and the recipient reports through `inNonReentrant()` that its reentrancy lock is held,
/// the call reverts with `B_RECIPIENT_LOCKED` and the message stays NEW. Every other failed
/// invocation is recorded as RETRIABLE as before, and the relayer is paid.
/// @dev Boundary: the recipients here are stand-ins that answer `inNonReentrant()` as the test
/// tells them to; none of them is entered reentrantly. The last test pins what the check assumes
/// about real recipients: an EssentialContract reports true exactly while one of its non-reentrant
/// functions runs. The harness runs `SignalService_WithoutProofVerification`, which accepts every
/// proof, so no proof is authenticated in these tests.
contract TestBridge2_processMessageRecipientLocked is TestBridge2Base {
    /// @dev Gas given to a relay that is expected to complete. It is several times what the relay
    /// needs, and it is bounded on purpose: a lock probe that received all the gas left would let
    /// the spinning recipient burn it, and the relay would then run out of gas.
    uint256 private constant _RELAY_GAS = 2_000_000;

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    function test_processMessage_RevertWhen_RelayedInvocationFailsAndRecipientIsLocked() public {
        LockReportingRecipient recipient = new LockReportingRecipient();
        recipient.setShouldRevert(true);
        recipient.setLocked(true);

        IBridge.Message memory message = _invocationMessage(1, address(recipient));
        uint256 relayerBalance = Carol.balance;
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        vm.prank(Carol);
        vm.expectRevert(Bridge.B_RECIPIENT_LOCKED.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // Nothing was recorded and nobody was paid.
        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.NEW);
        assertEq(Carol.balance, relayerBalance);
        assertEq(Alice.balance, ownerBalance);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(recipient.invocations(), 0);
    }

    function test_processMessage_DeliversMessageOnceRecipientIsUnlocked() public {
        LockReportingRecipient recipient = new LockReportingRecipient();
        recipient.setShouldRevert(true);
        recipient.setLocked(true);

        IBridge.Message memory message = _invocationMessage(2, address(recipient));
        bytes32 hash = eBridge.hashMessage(message);

        vm.prank(Carol);
        vm.expectRevert(Bridge.B_RECIPIENT_LOCKED.selector);
        eBridge.processMessage(message, FAKE_PROOF);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);

        // The recipient has left its non-reentrant function: it accepts the invocation again.
        recipient.setShouldRevert(false);
        recipient.setLocked(false);
        uint256 relayerBalance = Carol.balance;

        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(recipient.invocations(), 1);
        assertGt(Carol.balance, relayerBalance);
    }

    function test_processMessage_RecordsRetriableWhenRecipientIsNotLocked() public {
        LockReportingRecipient recipient = new LockReportingRecipient();
        recipient.setShouldRevert(true);

        _assertRelayRecordsRetriable(_invocationMessage(3, address(recipient)));
        assertEq(recipient.invocations(), 0);
    }

    function test_processMessage_RecordsRetriableWhenRecipientHasNoLockView() public {
        address recipient = address(new RejectingRecipient_WithoutLockView());

        _assertRelayRecordsRetriable(_invocationMessage(4, recipient));
    }

    function test_processMessage_RecordsRetriableWhenLockViewReturnsNonBool() public {
        address recipient = address(new RejectingRecipient_NonBoolLockView());

        _assertRelayRecordsRetriable(_invocationMessage(5, recipient));
    }

    function test_processMessage_RecordsRetriableWhenLockViewRunsOutOfGas() public {
        address recipient = address(new RejectingRecipient_SpinningLockView());

        _assertRelayRecordsRetriable(_invocationMessage(6, recipient));
    }

    function test_processMessage_RecordsRetriableWhenOwnerProcessesLockedRecipient() public {
        LockReportingRecipient recipient = new LockReportingRecipient();
        recipient.setShouldRevert(true);
        recipient.setLocked(true);

        IBridge.Message memory message = _invocationMessage(7, address(recipient));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        // The owner's path does not ask the recipient for its lock at all.
        vm.expectCall(address(recipient), abi.encodeCall(EssentialContract.inNonReentrant, ()), 0);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RETRIABLE);
        vm.prank(Alice);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.RETRIABLE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_FAILED);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);
        // No relayer took part, so the owner gets the whole fee back.
        assertEq(Alice.balance - ownerBalance, message.fee);
        assertEq(bridgeBalance - address(eBridge).balance, message.fee);
    }

    function test_processMessage_IgnoresLockWhenInvocationSucceeds() public {
        LockReportingRecipient recipient = new LockReportingRecipient();
        recipient.setLocked(true);

        IBridge.Message memory message = _invocationMessage(8, address(recipient));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 relayerBalance = Carol.balance;

        // The lock is only asked for after a failed invocation.
        vm.expectCall(address(recipient), abi.encodeCall(EssentialContract.inNonReentrant, ()), 0);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(recipient.invocations(), 1);
        assertGt(Carol.balance, relayerBalance);
    }

    // ---------------------------------------------------------------
    // inNonReentrant
    // ---------------------------------------------------------------

    // The assumption behind the lock check: an EssentialContract answers true to
    // `inNonReentrant()` while one of its non-reentrant functions runs, and false otherwise.
    function test_inNonReentrant_ReportsTrueOnlyInsideNonReentrantCall() public {
        NonReentrantHarness harness = new NonReentrantHarness();
        LockObserver observer = new LockObserver();

        assertFalse(harness.inNonReentrant());

        harness.enter(observer);
        assertTrue(observer.lockedDuringCallback());

        assertFalse(harness.inNonReentrant());
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev An L2 -> L1 message owned by Alice that invokes `_to` on Ethereum. It carries a fee
    /// and a gas limit, so a relayer may process it, and no value.
    /// @param _id The message id.
    /// @param _to The recipient to invoke.
    /// @return message_ The message.
    function _invocationMessage(
        uint64 _id,
        address _to
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_.id = _id;
        message_.srcChainId = taikoChainId;
        message_.destChainId = ethereumChainId;
        message_.srcOwner = Alice;
        message_.destOwner = Alice;
        message_.to = _to;
        message_.value = 0;
        message_.fee = 0.001 ether;
        message_.gasLimit = 1_000_000;
        message_.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, (""));
    }

    /// @dev Carol relays `_message`, whose recipient rejects the invocation without reporting a
    /// held lock. The failure must be recorded as it was before the lock check existed: the
    /// message becomes RETRIABLE, Carol is paid from the fee and Alice is refunded the rest.
    /// @param _message The message to relay.
    function _assertRelayRecordsRetriable(IBridge.Message memory _message) private {
        bytes32 hash = eBridge.hashMessage(_message);
        uint256 relayerBalance = Carol.balance;
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        // The recipient is asked for its lock, once.
        vm.expectCall(_message.to, abi.encodeCall(EssentialContract.inNonReentrant, ()), 1);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RETRIABLE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage{ gas: _RELAY_GAS }(_message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.RETRIABLE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_FAILED);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);

        uint256 relayerFee = Carol.balance - relayerBalance;
        assertGt(relayerFee, 0);
        assertEq(Alice.balance - ownerBalance, _message.fee - relayerFee);
        assertEq(bridgeBalance - address(eBridge).balance, _message.fee);
    }
}
