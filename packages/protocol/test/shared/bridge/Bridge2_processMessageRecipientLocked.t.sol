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

/// @dev Its `inNonReentrant()` fails, and the revert data it leaves behind is the ABI encoding of
/// true. Only the failure of the call tells that apart from a real answer.
contract RejectingRecipient_LockViewRevertingWithTrue is RejectingRecipient {
    function inNonReentrant() external pure returns (bool locked_) {
        locked_ = true;
        assembly ("memory-safe") {
            mstore(0x00, locked_)
            revert(0x00, 0x20)
        }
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

/// @dev A recipient built on EssentialContract the way the vaults are: it runs behind a proxy and
/// its `onMessageInvocation` is non-reentrant. `enter` is a second non-reentrant function, which
/// hands control to its caller while the lock is held. It stands in for the token call a vault
/// makes.
contract NonReentrantRecipient is EssentialContract, IMessageInvocable {
    uint256 public invocations;

    function init(address _owner) external initializer {
        __Essential_init(_owner);
    }

    function enter(bytes calldata _callback) external nonReentrant {
        (bool succeeded,) = msg.sender.call(_callback);
        if (!succeeded) revert CALLBACK_FAILED();
    }

    function onMessageInvocation(bytes calldata) external payable nonReentrant {
        ++invocations;
    }

    error CALLBACK_FAILED();
}

/// @dev A relayer that relays a message from inside a non-reentrant function of the message's
/// recipient, and keeps what `processMessage` reverted with. It accepts Ether, so a fee paid to it
/// would arrive.
contract ReenteringRelayer {
    Bridge private immutable _bridge;
    bytes public processMessageRevertData;

    constructor(Bridge _bridgeAddress) {
        _bridge = _bridgeAddress;
    }

    function relayFromInside(
        NonReentrantRecipient _recipient,
        IBridge.Message calldata _message
    )
        external
    {
        _recipient.enter(abi.encodeCall(this.relay, (_message)));
    }

    function relay(IBridge.Message calldata _message) external {
        try _bridge.processMessage(_message, "") { }
        catch (bytes memory revertData) {
            processMessageRevertData = revertData;
        }
    }

    receive() external payable { }
}

/// @dev Asks a recipient for its lock twice in one transaction, giving each call `ALLOWANCE` gas,
/// and records what the two calls cost.
contract LockViewGasMeter {
    /// @dev The figure the comment on `Bridge._LOCK_PROBE_GAS_LIMIT` says a proxied
    /// EssentialContract stays under. The bridge itself forwards 30,000.
    uint256 public constant ALLOWANCE = 10_000;

    bool public firstAnswered;
    uint256 public firstGas;
    uint256 public secondGas;

    function measure(NonReentrantRecipient _recipient) external {
        (firstAnswered, firstGas) = _ask(_recipient);
        (, secondGas) = _ask(_recipient);
    }

    function _ask(NonReentrantRecipient _recipient)
        private
        view
        returns (bool answered_, uint256 gasUsed_)
    {
        uint256 gasBefore = gasleft();
        try _recipient.inNonReentrant{ gas: ALLOWANCE }() returns (bool) {
            answered_ = true;
        } catch { }
        gasUsed_ = gasBefore - gasleft();
    }
}

/// @dev Regression tests for the lock check in `Bridge.processMessage`: when a relayed invocation
/// fails and the recipient reports through `inNonReentrant()` that its reentrancy lock is held,
/// the call reverts with `B_RECIPIENT_LOCKED` and the message stays NEW. Every other failed
/// invocation is recorded as RETRIABLE as before, and the relayer is paid.
/// @dev Boundary: most recipients here are stand-ins that answer `inNonReentrant()` as the test
/// tells them to and are never entered reentrantly. One test runs the real case end to end: a
/// relaying contract relays from inside a non-reentrant function of a proxied recipient built on
/// EssentialContract. No vault and no token takes part. The `inNonReentrant` tests pin what the
/// check assumes about such recipients: they report true exactly while one of their non-reentrant
/// functions runs, and they answer within the gas the bridge gives them. The harness runs
/// `SignalService_WithoutProofVerification`, which accepts every proof, so no proof is
/// authenticated in these tests.
contract TestBridge2_processMessageRecipientLocked is TestBridge2Base {
    /// @dev Gas given to a relay that is expected to complete. It is several times what the relay
    /// needs, and it is bounded on purpose: a lock probe that received all the gas left would let
    /// the spinning recipient burn it, and the relay would then run out of gas.
    uint256 private constant _RELAY_GAS = 2_000_000;

    /// @dev What the first access in a transaction costs on top of a repeated one (EIP-2929),
    /// added up over what a proxied recipient's answer touches: 2,500 for the proxy account, 2,000
    /// for its implementation slot and 2,500 for the implementation account.
    uint256 private constant _COLD_SURCHARGES = 7000;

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

    // The case the check exists for, with a recipient built on EssentialContract: the relayer is
    // inside the recipient when it relays, so the recipient's own lock makes the delivery fail.
    function test_processMessage_RevertWhen_RelayerReentersFromInsideRecipient() public {
        NonReentrantRecipient recipient = _deployRecipient();
        ReenteringRelayer relayer = new ReenteringRelayer(eBridge);

        IBridge.Message memory message = _invocationMessage(9, address(recipient));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        // The relayer catches the revert of `processMessage`, so this transaction succeeds and
        // what follows is not merely the effect of a transaction that was rolled back.
        relayer.relayFromInside(recipient, message);

        assertEq(
            relayer.processMessageRevertData(),
            abi.encodeWithSelector(Bridge.B_RECIPIENT_LOCKED.selector)
        );
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(address(relayer).balance, 0);
        assertEq(Alice.balance, ownerBalance);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(recipient.invocations(), 0);

        // An ordinary relay, made while the recipient is not inside any call, delivers the
        // message.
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

    function test_processMessage_RecordsRetriableWhenLockViewRevertsWithTrue() public {
        address recipient = address(new RejectingRecipient_LockViewRevertingWithTrue());

        _assertRelayRecordsRetriable(_invocationMessage(10, recipient));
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

    /// @dev The other assumption behind the lock check: a recipient can afford to answer. A
    /// proxied EssentialContract that nothing has touched yet in the transaction, which is when
    /// answering costs the most, answers within 10,000 gas, a third of what the bridge forwards.
    /// forge-config: default.isolate = true
    function test_inNonReentrant_AnswersWithinProbeGasWhenProxiedAndCold() public {
        NonReentrantRecipient recipient = _deployRecipient();
        LockViewGasMeter meter = new LockViewGasMeter();

        // In isolation mode this call is a transaction of its own, so the recipient's proxy, its
        // implementation slot and its implementation are all cold when the meter first asks.
        meter.measure(recipient);

        assertTrue(meter.firstAnswered());

        // The second call ran the same code with everything warm. If the first one did not cost
        // more by all three cold surcharges, it was not cold and the line above proves nothing.
        // A warm account or slot would shrink the gap by 2,000 or more; the 100 gas of slack is
        // for instructions that may differ between the two calls.
        uint256 firstGas = meter.firstGas();
        uint256 secondGas = meter.secondGas();
        console2.log("inNonReentrant() through a cold proxy:", firstGas);
        console2.log("inNonReentrant() through a warm proxy:", secondGas);
        assertGt(firstGas + 100, secondGas + _COLD_SURCHARGES);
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

    /// @dev Deploys a `NonReentrantRecipient` behind an ERC-1967 proxy, with the helper the tests
    /// deploy the vaults with.
    /// @return recipient_ The proxied recipient.
    function _deployRecipient() private returns (NonReentrantRecipient recipient_) {
        recipient_ = NonReentrantRecipient(
            deploy({
                name: "",
                impl: address(new NonReentrantRecipient()),
                data: abi.encodeCall(NonReentrantRecipient.init, (address(0)))
            })
        );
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
