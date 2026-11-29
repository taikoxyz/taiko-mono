// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";

/// @title BitmapReenteringRecipient
/// @notice A message recipient that, while it is being invoked, calls back into the bridge with a
/// prepared payload and records how that call ended.
/// @custom:security-contact security@taiko.xyz
contract BitmapReenteringRecipient is IMessageInvocable {
    /// @notice The calldata sent back to the bridge during the invocation.
    bytes public payload;

    /// @notice Whether the invocation happened and called back.
    bool public reentered;

    /// @notice Whether the call back into the bridge succeeded.
    bool public reentrySucceeded;

    /// @notice What the call back into the bridge returned.
    bytes public reentryReturndata;

    /// @notice Sets the calldata to send back to the bridge during the invocation.
    /// @param _payload The calldata.
    function arm(bytes calldata _payload) external {
        payload = _payload;
    }

    /// @inheritdoc IMessageInvocable
    function onMessageInvocation(bytes calldata) external payable {
        (reentrySucceeded, reentryReturndata) = msg.sender.call(payload);
        reentered = true;
    }
}

/// @title TestBridge2_processedBitmapBinding
/// @notice The bitmap is keyed by source chain and message ID alone, so these tests attack the
/// one thing that must not follow from that: a message that merely shares the ID of a processed
/// message being retried, failed or processed in its place.
/// @dev The forged messages here would all pass signal verification, because the fixture's signal
/// service accepts every proof. Nothing but the bridge's own records stops them. In production a
/// forged message additionally cannot be proven, since the source bridge assigns each ID once.
/// @dev Every scenario runs with the legacy `messageStatus` check still on and with it ended, in
/// which case the bitmap alone decides whether a message at or above the cutoff is processed.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapBinding is TestBridge2BitmapBase {
    uint64 private constant CUTOFF = 300;

    /// @dev The ID of the genuine message that the forgeries reuse.
    uint64 private constant ID = 1000;

    /// @dev The implementation of a first bitmap deployment: the legacy check never ends.
    address private implLegacyCheckOn;

    /// @dev The implementation of a later deployment: the legacy check ends at the cutoff.
    address private implLegacyCheckEnded;

    /// @notice Deploys the fixture and both implementations.
    function setUp() public override {
        super.setUp();
        implLegacyCheckOn = _newBridgeImpl(CUTOFF, NEVER);
        implLegacyCheckEnded = _newBridgeImpl(CUTOFF, CUTOFF);
    }

    // ---------------------------------------------------------------
    // A message left RETRIABLE
    // ---------------------------------------------------------------

    /// @notice A message that shares the source chain and ID of a RETRIABLE message, but differs in
    /// recipient, value, owner, data or anything else, cannot be retried, failed or processed, and
    /// the genuine message is still retried exactly once.
    function test_retryMessage_RevertWhen_MessageOnlySharesIdOfRetriableMessage() public {
        _assertForgeriesGetNothing(implLegacyCheckOn, true);
    }

    /// @notice Same as above when the bitmap alone decides whether a message is processed.
    function test_retryMessage_RevertWhen_MessageOnlySharesIdOfRetriableMessageAndLegacyCheckEnded()
        public
    {
        _assertForgeriesGetNothing(implLegacyCheckEnded, true);
    }

    // ---------------------------------------------------------------
    // A delivered message
    // ---------------------------------------------------------------

    /// @notice A message that shares the source chain and ID of a delivered message, but differs
    /// in recipient, value, owner, data or anything else, cannot be processed, retried or failed.
    function test_processMessage_RevertWhen_MessageOnlySharesIdOfDeliveredMessage() public {
        _assertForgeriesGetNothing(implLegacyCheckOn, false);
    }

    /// @notice Same as above when the bitmap alone decides whether a message is processed.
    function test_processMessage_RevertWhen_MessageOnlySharesIdOfDeliveredMessageAndLegacyCheckEnded()
        public
    {
        _assertForgeriesGetNothing(implLegacyCheckEnded, false);
    }

    // ---------------------------------------------------------------
    // Arbitrary forgeries
    // ---------------------------------------------------------------

    /// @notice Whatever else a message says, once it shares the source chain and ID of a processed
    /// message it cannot be processed, retried or failed, and no Ether leaves the bridge.
    /// @param _forged The forged message. Its ID and chain IDs are overwritten with the genuine
    /// message's, everything else is the fuzzer's.
    /// @param _retriable Whether the genuine message was left RETRIABLE rather than delivered.
    /// @param _legacyCheckEnded Whether the bitmap alone decides, without the legacy check.
    function testFuzz_retryMessage_RevertWhen_AnyMessageOnlySharesIdOfProcessedMessage(
        IBridge.Message memory _forged,
        bool _retriable,
        bool _legacyCheckEnded
    )
        public
    {
        _upgradeBridgeTo(_legacyCheckEnded ? implLegacyCheckEnded : implLegacyCheckOn);
        IBridge.Message memory genuine = _processGenuine(_retriable);

        _forged.id = genuine.id;
        _forged.srcChainId = genuine.srcChainId;
        _forged.destChainId = genuine.destChainId;
        vm.assume(eBridge.hashMessage(_forged) != eBridge.hashMessage(genuine));

        uint256 bridgeBalance = address(eBridge).balance;
        uint256 ownerBalance = _forged.destOwner.balance;
        uint256 recipientBalance = _forged.to.balance;

        _assertForgeryRejected(_forged);

        assertEq(address(eBridge).balance, bridgeBalance, "bridge balance");
        assertEq(_forged.destOwner.balance, ownerBalance, "forged owner balance");
        assertEq(_forged.to.balance, recipientBalance, "forged recipient balance");
        assertEq(_word(taikoChainId, ID), _bit(ID), "bitmap word");
        _assertGenuineStatus(genuine, _retriable);
    }

    // ---------------------------------------------------------------
    // Reentrancy
    // ---------------------------------------------------------------

    /// @notice The bit of a message is set only after its recipient was invoked. A recipient that
    /// uses that window to process a second message with the same ID is stopped by the reentrancy
    /// lock, and by the bit once the first claim has completed.
    function test_processMessage_RevertWhen_RecipientProcessesSameIdDuringItsInvocation() public {
        _upgradeBridgeTo(implLegacyCheckEnded);
        BitmapReenteringRecipient recipient = new BitmapReenteringRecipient();

        IBridge.Message memory genuine = _taikoMessage(ID, address(recipient));
        genuine.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, (""));
        // Room for the recipient's bookkeeping, which creates storage slots, under the current gas
        // schedule and under Amsterdam's state gas.
        genuine.gasLimit = 3_000_000;
        IBridge.Message memory forged = _taikoMessage(ID, David);
        forged.destOwner = address(recipient);
        forged.value = 1000 ether;
        recipient.arm(abi.encodeCall(IBridge.processMessage, (forged, FAKE_PROOF)));
        uint256 bridgeBalance = address(eBridge).balance;

        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));

        assertTrue(recipient.reentered());
        assertFalse(recipient.reentrySucceeded());
        assertEq(
            recipient.reentryReturndata(),
            abi.encodeWithSelector(EssentialContract.REENTRANT_CALL.selector)
        );
        assertEq(David.balance, 0);
        assertEq(address(recipient).balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);

        _assertForgeryRejected(forged);
        assertEq(David.balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Runs the forgery scenario: a genuine message with `ID` is processed, a series of
    /// forgeries that reuse its ID is thrown at every entry point, and nothing may come of it.
    /// @param _impl The bridge implementation to run on.
    /// @param _retriable Whether the genuine message is left RETRIABLE rather than delivered.
    function _assertForgeriesGetNothing(address _impl, bool _retriable) private {
        _upgradeBridgeTo(_impl);
        IBridge.Message memory genuine = _processGenuine(_retriable);
        IBridge.Message[] memory forgeries = _forgeries(genuine);
        uint256 bridgeBalance = address(eBridge).balance;

        for (uint256 i; i < forgeries.length; ++i) {
            _assertForgeryRejected(forgeries[i]);
        }

        assertEq(address(eBridge).balance, bridgeBalance, "bridge balance");
        assertEq(David.balance, 0, "attacker balance");
        assertEq(_word(taikoChainId, ID), _bit(ID), "bitmap word");
        _assertGenuineStatus(genuine, _retriable);
        if (!_retriable) return;

        // The genuine message is still the one message with this ID that can be retried, and it
        // pays its own value to its own recipient.
        vm.prank(Carol);
        eBridge.retryMessage(genuine, false);
        _assertStatus(genuine, IBridge.Status.DONE, IBridge.Status.DONE);
        assertEq(address(rejectingRecipient).balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge balance");

        for (uint256 i; i < forgeries.length; ++i) {
            _assertForgeryRejected(forgeries[i]);
        }
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge balance");
        assertEq(David.balance, 0, "attacker balance");
    }

    /// @dev Has the genuine message with `ID` processed, delivered to Zachary or left RETRIABLE at
    /// the rejecting recipient. Afterwards that recipient accepts Ether, so that a forged retry
    /// reaching the invocation would not be saved by a failing delivery.
    /// @param _retriable Whether the message is left RETRIABLE rather than delivered.
    /// @return genuine_ The genuine message.
    function _processGenuine(bool _retriable) private returns (IBridge.Message memory genuine_) {
        genuine_ = _taikoMessage(ID, _retriable ? address(rejectingRecipient) : Zachary);
        IBridge.Status status = _process(genuine_, Carol);
        assertEq(uint8(status), uint8(_retriable ? IBridge.Status.RETRIABLE : IBridge.Status.DONE));
        rejectingRecipient.setRejecting(false);
    }

    /// @dev Asserts that the genuine message still has the status its processing gave it.
    /// @param _genuine The genuine message.
    /// @param _retriable Whether it was left RETRIABLE rather than delivered.
    function _assertGenuineStatus(
        IBridge.Message memory _genuine,
        bool _retriable
    )
        private
        view
    {
        if (_retriable) {
            _assertStatus(_genuine, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);
        } else {
            _assertStatus(_genuine, IBridge.Status.NEW, IBridge.Status.DONE);
        }
    }

    /// @dev Builds the forgeries: copies of the genuine message that keep its source chain and ID
    /// and change what an attacker would want to change, one field at a time and all at once.
    /// David is the attacker.
    /// @param _genuine The genuine message.
    /// @return forgeries_ The forged messages.
    function _forgeries(IBridge.Message memory _genuine)
        private
        view
        returns (IBridge.Message[] memory forgeries_)
    {
        forgeries_ = new IBridge.Message[](10);
        for (uint256 i; i < forgeries_.length; ++i) {
            forgeries_[i] = _copy(_genuine);
        }

        // Another recipient.
        forgeries_[0].to = David;
        // A larger value.
        forgeries_[1].value = 1000 ether;
        // Another owner, who would receive refunds and may fail the message.
        forgeries_[2].destOwner = David;
        // Calldata the recipient would be invoked with.
        forgeries_[3].data = abi.encodeCall(IMessageInvocable.onMessageInvocation, ("drain"));
        // Calldata that cannot be invoked, which turns a retry into a refund to the owner.
        forgeries_[4].data = hex"deadbeef";
        forgeries_[4].destOwner = David;
        // No recipient at all, which refunds the value to the owner right away.
        forgeries_[5].to = address(0);
        forgeries_[5].destOwner = David;
        // A fee, which a claim pays out of the bridge's balance.
        forgeries_[6].fee = 1 ether;
        // Another sender on the source chain.
        forgeries_[7].from = David;
        forgeries_[7].srcOwner = David;
        // No gas limit, which reserves the claim for the owner.
        forgeries_[8].gasLimit = 0;
        forgeries_[8].destOwner = David;
        // Everything at once, for the bridge's whole balance.
        forgeries_[9].from = David;
        forgeries_[9].srcOwner = David;
        forgeries_[9].destOwner = David;
        forgeries_[9].to = David;
        forgeries_[9].value = address(eBridge).balance;
    }

    /// @dev Throws a forged message at every entry point that could release Ether or change a
    /// status, as its claimed owner, as the attacker and as a relayer, and asserts that each call
    /// reverts with `B_INVALID_STATUS` and that the forgery leaves no trace.
    /// @param _forged The forged message.
    function _assertForgeryRejected(IBridge.Message memory _forged) private {
        bytes32 hash = eBridge.hashMessage(_forged);
        address[3] memory callers = [_forged.destOwner, David, Carol];

        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            eBridge.retryMessage(_forged, false);

            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            eBridge.retryMessage(_forged, true);

            // A relayer is turned away earlier when the message has no gas limit.
            if (callers[i] == _forged.destOwner || _forged.gasLimit != 0) {
                _expectProcessRevert(
                    _forged, callers[i], FAKE_PROOF, Bridge.B_INVALID_STATUS.selector
                );
                _expectProcessRevert(
                    _forged, callers[i], SOME_PROOF, Bridge.B_INVALID_STATUS.selector
                );
            }
        }

        // Only the claimed owner gets past the permission check of `failMessage`.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_forged.destOwner);
        eBridge.failMessage(_forged);

        assertEq(uint8(eBridge.messageStatus(hash)), uint8(IBridge.Status.NEW), "forged status");
        assertFalse(
            eSignalService.isSignalSent(address(eBridge), eBridge.signalForFailedMessage(hash)),
            "failure signal for the forgery"
        );
    }
}
