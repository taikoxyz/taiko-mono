// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { DelegateController } from "src/layer2/governance/DelegateController.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import {
    MessageReceiver_CallingBridge
} from "test/shared/bridge/helpers/MessageReceiver_CallingBridge.sol";

/// @title TestBridge2_clearProcessedIds
/// @notice `clearProcessedIds`, the owner's recovery after a forged proof: a forged message has
/// taken a message ID in the processed-ID bitmap, which blocks the genuine message that the source
/// chain sends under that ID. The function releases the ID and marks the forged message's hash
/// DONE, so that the genuine message can be processed and the forged one cannot. It runs while
/// the bridge is paused, or from inside a message the bridge is executing, accepts each message
/// once, and is refused after the expiry the caller gives it.
/// @dev The fixture's signal service accepts every proof, which is the situation the function is
/// for: every forged message here verifies, and only the bridge's own records hold it back. David
/// receives the forged payouts, Zachary the genuine ones. The owner acts on the bridge directly
/// here, except in the tests of a release made from inside a message, where the bridge is handed
/// to the real `DelegateController`. `DelegateController_clearProcessedIds.t.sol` covers that
/// owner on a bridge without a pauser, as on Taiko, which is where the expiry matters. `Bridge2_invalidateMessages.t.sol` covers the repair of a
/// release that was sent with the wrong message.
/// @dev The tests whose name contains `Hazard` pin what a wrong call does. The bitmap does not
/// record which message took an ID, so the function cannot check its input against it. They
/// document behaviour to avoid, not behaviour to rely on.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_clearProcessedIds is TestBridge2BitmapBase {
    /// @dev A message ID in the second bitmap word, away from both of its ends.
    uint64 private constant _ID = 300;

    /// @dev The expiry of the releases in the tests of the expiry.
    uint64 private constant _EXPIRY = 1_800_000_000;

    /// @dev The account on Taiko whose messages the DelegateController executes, in the tests of a
    /// release made from inside a message.
    address private _daoController = randAddress();

    /// @dev The bridge gets a pauser, who may pause it and must not be able to release IDs.
    /// @return The pauser, Emma.
    function getPauser() internal view override returns (address) {
        return Emma;
    }

    // ---------------------------------------------------------------
    // Access, pause state and input checks
    // ---------------------------------------------------------------

    /// @notice Only the owner may release IDs, whether the bridge is paused or not: not the
    /// pauser, not the owner or the recipient of the message, not a relayer.
    function test_clearProcessedIds_RevertWhen_CallerIsNotOwner() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message[] memory messages = _one(forged);
        assertEq(eBridge.pauser(), Emma);
        assertEq(eBridge.owner(), deployer);

        address[5] memory callers = [Emma, Bob, David, Carol, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            eBridge.clearProcessedIds(messages, NO_EXPIRY);
        }

        // The pauser can pause the bridge, which does not make the release its own to make.
        vm.prank(Emma);
        eBridge.pause();
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            eBridge.clearProcessedIds(messages, NO_EXPIRY);
        }

        _assertRecord(forged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
    }

    /// @notice The owner cannot release an ID by calling a running bridge directly: the call
    /// reverts and changes nothing. Once the bridge is paused the same call goes through.
    function test_clearProcessedIds_RevertWhen_NotPaused() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message[] memory messages = _one(forged);
        assertFalse(eBridge.paused());

        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(deployer);
        eBridge.clearProcessedIds(messages, NO_EXPIRY);

        _assertRecord(forged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));

        // Paused and unpaused again, the bridge still refuses.
        _pause();
        _unpause();
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(deployer);
        eBridge.clearProcessedIds(messages, NO_EXPIRY);
        _assertRecord(forged, IBridge.Status.NEW, true);

        // Nothing but the pause made the difference.
        _pause();
        vm.prank(deployer);
        eBridge.clearProcessedIds(messages, NO_EXPIRY);
        assertTrue(eBridge.paused());
        assertFalse(_isMarked(taikoChainId, _ID));
        assertTrue(_isCleared(forged));
    }

    /// @notice An empty list is rejected.
    function test_clearProcessedIds_RevertWhen_NoMessages() public {
        _expectClearRevert(new IBridge.Message[](0), Bridge.B_INVALID_VALUE.selector);
    }

    /// @notice A message that names another chain as its destination is rejected, even when the
    /// ID it carries is processed here: such a message was never processed on this chain, so
    /// marking its hash would mark the wrong message.
    function test_clearProcessedIds_RevertWhen_DestChainIsNotThisChain() public {
        IBridge.Message memory forged = _deliverForged(_ID);

        uint64[3] memory elsewhere = [taikoChainId, ethereumChainId + 1, 0];
        for (uint256 i; i < elsewhere.length; ++i) {
            IBridge.Message memory other = _copy(forged);
            other.destChainId = elsewhere[i];

            _expectClearRevert(other, Bridge.B_INVALID_CHAINID.selector);
            _assertRecord(other, IBridge.Status.NEW, true);
            assertFalse(_isCleared(other));
        }

        _assertRecord(forged, IBridge.Status.NEW, true);

        // Nothing but the destination chain made the difference.
        _clear(forged);
        _assertRecord(forged, IBridge.Status.DONE, false);
    }

    /// @notice A message whose ID is not marked as processed is rejected: an ID nobody processed,
    /// the IDs next to a processed one, and the same ID of another source chain or of this chain.
    function test_clearProcessedIds_RevertWhen_IdNotProcessed() public {
        IBridge.Message memory forged = _deliverForged(_ID);

        IBridge.Message memory other = _taikoMessage(_ID - 1, David);
        _expectClearRevert(other, Bridge.B_INVALID_STATUS.selector);
        other.id = _ID + 1;
        _expectClearRevert(other, Bridge.B_INVALID_STATUS.selector);
        other.id = _ID + 256;
        _expectClearRevert(other, Bridge.B_INVALID_STATUS.selector);
        assertFalse(_isCleared(other));

        other = _copy(forged);
        other.srcChainId = taikoChainId + 1;
        _expectClearRevert(other, Bridge.B_INVALID_STATUS.selector);
        other.srcChainId = ethereumChainId;
        _expectClearRevert(other, Bridge.B_INVALID_STATUS.selector);
        other.srcChainId = 0;
        _expectClearRevert(other, Bridge.B_INVALID_STATUS.selector);
        assertFalse(_isCleared(other));

        // The processed message next to all of them is released as usual.
        _assertRecord(forged, IBridge.Status.NEW, true);
        _clear(forged);
        _assertRecord(forged, IBridge.Status.DONE, false);
    }

    /// @notice A message that was processed before the bitmap existed has a `messageStatus` entry
    /// and no bit, so there is no ID to release and the call is rejected, whatever the entry says.
    function test_clearProcessedIds_RevertWhen_MessageHasOnlyALegacyRecord() public {
        IBridge.Message memory delivered = _taikoMessage(_ID, Zachary);
        IBridge.Message memory parked = _taikoMessage(_ID + 1, address(rejectingRecipient));
        _storeLegacyStatus(delivered, IBridge.Status.DONE);
        _storeLegacyStatus(parked, IBridge.Status.RETRIABLE);

        _expectClearRevert(delivered, Bridge.B_INVALID_STATUS.selector);
        _expectClearRevert(parked, Bridge.B_INVALID_STATUS.selector);

        _assertRecord(delivered, IBridge.Status.DONE, false);
        _assertRecord(parked, IBridge.Status.RETRIABLE, false);
        assertFalse(_isCleared(delivered));
        assertFalse(_isCleared(parked));
    }

    /// @notice A batch that names the same ID twice is rejected as a whole, whether it repeats one
    /// message or lists two different messages under the ID: the second entry finds the message
    /// already handled, or the bit already cleared, by the first.
    function test_clearProcessedIds_RevertWhen_BatchRepeatsAnId() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory other = _copy(forged);
        other.value = 2 * VALUE;
        IBridge.Message[] memory messages = new IBridge.Message[](2);
        messages[0] = forged;

        messages[1] = forged;
        _expectClearRevert(messages, Bridge.B_INVALID_STATUS.selector);

        messages[1] = other;
        _expectClearRevert(messages, Bridge.B_INVALID_STATUS.selector);

        // Nothing of the rejected batches stuck.
        _assertRecord(forged, IBridge.Status.NEW, true);
        _assertRecord(other, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));
        assertFalse(_isCleared(other));
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");

        // The forged message alone is still released.
        _clear(forged);
        _assertRecord(forged, IBridge.Status.DONE, false);
    }

    /// @notice One invalid entry rejects the whole batch: the valid entries before it are not
    /// released and not recorded as handled.
    function test_clearProcessedIds_RevertWhen_OneMessageOfTheBatchIsInvalid() public {
        IBridge.Message[] memory messages = new IBridge.Message[](3);
        messages[0] = _deliverForged(_ID);
        messages[1] = _deliverForged(_ID + 1);
        // Never processed.
        messages[2] = _taikoMessage(_ID + 2, David);

        _expectClearRevert(messages, Bridge.B_INVALID_STATUS.selector);

        // Processed, but destined for another chain.
        messages[2] = _copy(messages[1]);
        messages[2].destChainId = taikoChainId;
        _expectClearRevert(messages, Bridge.B_INVALID_CHAINID.selector);

        _assertRecord(messages[0], IBridge.Status.NEW, true);
        _assertRecord(messages[1], IBridge.Status.NEW, true);
        assertFalse(_isCleared(messages[0]));
        assertFalse(_isCleared(messages[1]));
        assertEq(_word(taikoChainId, _ID), _bit(_ID) | _bit(_ID + 1), "bitmap word");
    }

    // ---------------------------------------------------------------
    // From inside a message the bridge is executing
    // ---------------------------------------------------------------

    /// @notice An owner that is a contract releases an ID from inside a message the bridge is
    /// executing, on a bridge that is running and has a pauser: neither the pauser nor the owner
    /// pauses it. The same call by that owner outside a message is refused. The release has its
    /// usual effects, the owner's message is recorded as processed, and the genuine message is
    /// delivered afterwards.
    function test_clearProcessedIds_AcceptedFromInsideAMessageOnRunningBridge() public {
        DelegateController controller = _handBridgeToController();
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        bytes32 hash = eBridge.hashMessage(forged);
        assertEq(eBridge.pauser(), Emma);
        assertFalse(eBridge.paused());
        assertFalse(eBridge.inNonReentrant());

        // Outside a message, the owner is turned away by the running bridge.
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(address(controller));
        eBridge.clearProcessedIds(_one(forged), NO_EXPIRY);

        IBridge.Message memory release = _ownerMessage(_ID + 1, controller, _releaseActions(forged));
        vm.recordLogs();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(taikoChainId, _ID, hash);
        assertEq(uint8(_process(release, Carol)), uint8(IBridge.Status.DONE));

        _assertNeverPaused();
        assertFalse(eBridge.inNonReentrant());
        _assertRecord(forged, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));
        _assertRecord(genuine, IBridge.Status.NEW, false);
        _assertRecord(release, IBridge.Status.NEW, true);
        assertEq(_word(taikoChainId, _ID), _bit(_ID + 1), "bitmap word");

        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(genuine);
        _assertNotProcessable(forged);
        _assertNotProcessable(release);
    }

    /// @notice What makes a release from inside a message safe without a pause: while the
    /// owner's message is executed, the bridge refuses every other message. A contract that the
    /// owner's batch calls right after the release, when the ID is already free, tries to process
    /// the genuine message under that ID and to retry and to fail a RETRIABLE message. Every
    /// attempt ends in `REENTRANT_CALL`. Once the execution is over, the genuine message is
    /// processed, once.
    function test_clearProcessedIds_NoMessageIsProcessedWhileTheReleaseIsExecuting() public {
        DelegateController controller = _handBridgeToController();
        MessageReceiver_CallingBridge intruder = new MessageReceiver_CallingBridge(address(eBridge));
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        IBridge.Message memory parked = _taikoMessage(_ID + 2, address(rejectingRecipient));
        assertEq(uint8(_process(parked, Carol)), uint8(IBridge.Status.RETRIABLE));
        // A retry of the parked message would deliver it from now on.
        rejectingRecipient.setRejecting(false);

        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(IBridge.processMessage, (genuine, FAKE_PROOF));
        calls[1] = abi.encodeCall(IBridge.retryMessage, (parked, false));
        calls[2] = abi.encodeCall(IBridge.failMessage, (parked));
        intruder.arm(calls);

        Controller.Action[] memory actions = new Controller.Action[](2);
        actions[0] = _releaseActions(forged)[0];
        actions[1] = Controller.Action({
            target: address(intruder),
            value: 0,
            data: abi.encodeCall(MessageReceiver_CallingBridge.callBridge, ())
        });
        uint256 bridgeBalance = address(eBridge).balance;

        assertEq(
            uint8(_process(_ownerMessage(_ID + 1, controller, actions), Carol)),
            uint8(IBridge.Status.DONE)
        );

        // The release went through, and nothing else did.
        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertRefusedAsReentrant(intruder, calls.length);
        _assertRecord(genuine, IBridge.Status.NEW, false);
        _assertRecord(parked, IBridge.Status.RETRIABLE, true);
        assertEq(Zachary.balance, 0);
        assertEq(address(rejectingRecipient).balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);

        // The same calls are accepted once the execution is over.
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        vm.prank(Carol);
        eBridge.retryMessage(parked, false);
        assertEq(Zachary.balance, VALUE);
        assertEq(address(rejectingRecipient).balance, VALUE);
        _assertNotProcessable(genuine);
    }

    /// @notice The lock that the rule above rests on, from the side of an ordinary recipient: a
    /// recipient that calls `processMessage` or `retryMessage` while its own message is being
    /// executed, for its own message, for another message or for a RETRIABLE one, is refused
    /// with `REENTRANT_CALL`, and its own message is still delivered.
    function test_processMessage_RevertWhen_RecipientCallsBackWhileItsMessageIsExecuted() public {
        MessageReceiver_CallingBridge recipient =
            new MessageReceiver_CallingBridge(address(eBridge));
        IBridge.Message memory own = _recipientMessage(_ID, recipient);
        IBridge.Message memory other = _taikoMessage(_ID + 1, Zachary);
        IBridge.Message memory parked = _taikoMessage(_ID + 2, address(rejectingRecipient));
        assertEq(uint8(_process(parked, Carol)), uint8(IBridge.Status.RETRIABLE));
        rejectingRecipient.setRejecting(false);

        bytes[] memory calls = new bytes[](4);
        calls[0] = abi.encodeCall(IBridge.processMessage, (own, FAKE_PROOF));
        calls[1] = abi.encodeCall(IBridge.processMessage, (other, FAKE_PROOF));
        calls[2] = abi.encodeCall(IBridge.retryMessage, (own, false));
        calls[3] = abi.encodeCall(IBridge.retryMessage, (parked, false));
        recipient.arm(calls);

        assertEq(uint8(_process(own, Carol)), uint8(IBridge.Status.DONE));

        _assertRefusedAsReentrant(recipient, calls.length);
        _assertRecord(own, IBridge.Status.NEW, true);
        _assertRecord(other, IBridge.Status.NEW, false);
        _assertRecord(parked, IBridge.Status.RETRIABLE, true);
        assertEq(address(recipient).balance, VALUE);
        assertEq(Zachary.balance, 0);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    /// @notice Being inside a message execution opens the release to the owner only. A recipient
    /// that calls `clearProcessedIds` while its message is executed is refused as a non-owner,
    /// and so is a contract that the owner itself calls during its own batch.
    function test_clearProcessedIds_RevertWhen_NonOwnerCallsFromInsideAMessage() public {
        MessageReceiver_CallingBridge nonOwner = new MessageReceiver_CallingBridge(address(eBridge));
        IBridge.Message memory forged = _deliverForged(_ID);
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(Bridge.clearProcessedIds, (_one(forged), NO_EXPIRY));
        nonOwner.arm(calls);
        bytes memory notOwner =
            abi.encodeWithSignature("Error(string)", "Ownable: caller is not the owner");

        // As the recipient of a message.
        assertEq(
            uint8(_process(_recipientMessage(_ID + 1, nonOwner), Carol)), uint8(IBridge.Status.DONE)
        );
        assertEq(nonOwner.callCount(), 1);
        (bool succeeded, bytes memory returndata) = nonOwner.outcome(0);
        assertFalse(succeeded);
        assertEq(returndata, notOwner);
        _assertRecord(forged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));

        // As a contract the owner calls while it executes a message of its own.
        DelegateController controller = _handBridgeToController();
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = Controller.Action({
            target: address(nonOwner),
            value: 0,
            data: abi.encodeCall(MessageReceiver_CallingBridge.callBridge, ())
        });
        assertEq(
            uint8(_process(_ownerMessage(_ID + 2, controller, actions), Carol)),
            uint8(IBridge.Status.DONE)
        );
        assertEq(nonOwner.callCount(), 2);
        (succeeded, returndata) = nonOwner.outcome(1);
        assertFalse(succeeded);
        assertEq(returndata, notOwner);
        _assertRecord(forged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));
    }

    // ---------------------------------------------------------------
    // Expiry
    // ---------------------------------------------------------------

    /// @notice A release is accepted in the very second its expiry names: the expiry is the last
    /// timestamp at which the call goes through.
    function test_clearProcessedIds_AcceptedAtExactlyTheExpiry() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        bytes32 hash = eBridge.hashMessage(forged);

        vm.warp(_EXPIRY);
        _pause();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(taikoChainId, _ID, hash);
        _clearWhilePaused(_one(forged), _EXPIRY);
        _unpause();

        _assertRecord(forged, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));
    }

    /// @notice One second after its expiry a release is refused with `B_RELEASE_EXPIRED`, and it
    /// stays refused at any later time. Nothing changes: the forged message keeps its ID and is
    /// not recorded as handled. The same release with an expiry that has not passed goes through.
    function test_clearProcessedIds_RevertWhen_ExpiryHasPassed() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message[] memory messages = _one(forged);

        uint256[3] memory later =
            [uint256(_EXPIRY) + 1, uint256(_EXPIRY) + 365 days, uint256(type(uint64).max)];
        for (uint256 i; i < later.length; ++i) {
            vm.warp(later[i]);
            _expectClearRevert(messages, _EXPIRY, Bridge.B_RELEASE_EXPIRED.selector);

            _assertRecord(forged, IBridge.Status.NEW, true);
            assertFalse(_isCleared(forged));
            assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        }

        // Nothing but the expiry made the difference.
        vm.warp(uint256(_EXPIRY) + 1);
        _pause();
        _clearWhilePaused(messages, _EXPIRY + 1);
        _unpause();
        _assertRecord(forged, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));
    }

    /// @notice A release without an expiry, which is what a zero in that argument amounts to, is
    /// refused at every timestamp a block can have: zero has always passed.
    function test_clearProcessedIds_RevertWhen_ExpiryIsZero() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message[] memory messages = _one(forged);

        uint256[4] memory timestamps = [uint256(1), 2, _EXPIRY, type(uint64).max];
        for (uint256 i; i < timestamps.length; ++i) {
            vm.warp(timestamps[i]);
            _expectClearRevert(messages, 0, Bridge.B_RELEASE_EXPIRED.selector);
        }

        _assertRecord(forged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));
    }

    /// @notice The expiry is checked after the caller and the pause state and before anything
    /// about the messages. An expired release is refused as expired whatever it lists: nothing, a
    /// message for another chain, an ID nobody processed, a message released before. Someone who
    /// is not the owner, and the owner on a running bridge, are turned away before the expiry is
    /// looked at.
    function test_clearProcessedIds_RevertWhen_ExpiredWhateverTheMessages() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory released = _deliverForged(_ID + 1);
        _clear(released);
        IBridge.Message memory elsewhere = _copy(forged);
        elsewhere.destChainId = taikoChainId;
        IBridge.Message[] memory messages = _one(forged);

        vm.warp(uint256(_EXPIRY) + 1);

        // Each of these lists is refused for a reason of its own while the expiry has not passed.
        uint64 notExpired = _EXPIRY + 1;
        _expectClearRevert(new IBridge.Message[](0), notExpired, Bridge.B_INVALID_VALUE.selector);
        _expectClearRevert(_one(elsewhere), notExpired, Bridge.B_INVALID_CHAINID.selector);
        _expectClearRevert(
            _one(_taikoMessage(_ID + 2, David)), notExpired, Bridge.B_INVALID_STATUS.selector
        );
        _expectClearRevert(_one(released), notExpired, Bridge.B_INVALID_STATUS.selector);

        // Expired, all of them are refused as expired.
        _expectClearRevert(new IBridge.Message[](0), _EXPIRY, Bridge.B_RELEASE_EXPIRED.selector);
        _expectClearRevert(_one(elsewhere), _EXPIRY, Bridge.B_RELEASE_EXPIRED.selector);
        _expectClearRevert(
            _one(_taikoMessage(_ID + 2, David)), _EXPIRY, Bridge.B_RELEASE_EXPIRED.selector
        );
        _expectClearRevert(_one(released), _EXPIRY, Bridge.B_RELEASE_EXPIRED.selector);

        // The caller and the pause state come first.
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(deployer);
        eBridge.clearProcessedIds(messages, _EXPIRY);
        vm.expectRevert("Ownable: caller is not the owner");
        vm.prank(Emma);
        eBridge.clearProcessedIds(messages, _EXPIRY);
        _pause();
        vm.expectRevert("Ownable: caller is not the owner");
        vm.prank(Emma);
        eBridge.clearProcessedIds(messages, _EXPIRY);
        _unpause();

        _assertRecord(forged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(forged));
    }

    /// @notice Around any expiry: a release is accepted at every timestamp up to and including the
    /// expiry and refused at every later one, and a refused release changes nothing.
    /// @param _expiry The expiry of the release.
    /// @param _distance How far the block timestamp is from the expiry, in seconds.
    /// @param _after Whether the block timestamp lies after the expiry rather than before it.
    function testFuzz_clearProcessedIds_AcceptedUntilTheExpiryAndRefusedAfter(
        uint64 _expiry,
        uint8 _distance,
        bool _after
    )
        public
    {
        IBridge.Message memory forged = _deliverForged(_ID);
        uint256 distance = _after ? uint256(_distance) : bound(uint256(_distance), 0, _expiry);
        uint256 timestamp = _after ? uint256(_expiry) + distance : uint256(_expiry) - distance;
        bool expired = timestamp > _expiry;
        assertEq(expired, _after && _distance != 0);

        vm.warp(timestamp);
        _pause();
        if (expired) vm.expectRevert(Bridge.B_RELEASE_EXPIRED.selector);
        _clearWhilePaused(_one(forged), _expiry);
        _unpause();

        _assertRecord(forged, expired ? IBridge.Status.NEW : IBridge.Status.DONE, expired);
        assertEq(_isCleared(forged), !expired);
    }

    // ---------------------------------------------------------------
    // Each message once
    // ---------------------------------------------------------------

    /// @notice A message whose ID was released cannot be passed again: the repeat reverts and
    /// changes nothing.
    function test_clearProcessedIds_RevertWhen_MessageWasAlreadyCleared() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        _clear(forged);
        _assertRecord(forged, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));

        _expectClearRevert(forged, Bridge.B_INVALID_STATUS.selector);

        _assertRecord(forged, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));
        assertEq(_word(taikoChainId, _ID), 0, "bitmap word");
    }

    /// @notice The sequence the once-only rule is for. A forged message takes an ID and is
    /// released; the genuine message under that ID is delivered, which marks the ID again; a second
    /// release of the forged message is refused. Had it gone through, it would have cleared the
    /// genuine message's bit and the genuine message could have been processed a second time.
    function test_clearProcessedIds_RevertWhen_RepeatedAfterGenuineMessageTookTheId() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        _clear(forged);

        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertRecord(genuine, IBridge.Status.NEW, true);
        uint256 bridgeBalance = address(eBridge).balance;

        // The ID is marked again, by the genuine message this time, so only the record of the
        // first release stands between the repeat and the genuine message's bit.
        _expectClearRevert(forged, Bridge.B_INVALID_STATUS.selector);

        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertRecord(forged, IBridge.Status.DONE, true);
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        _assertNotProcessable(genuine);
        _assertNotProcessable(forged);
        assertEq(Zachary.balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    /// @notice A batch that contains a message released earlier is refused as a whole, wherever
    /// the repeat stands in it, and leaves nothing changed: the other forged message of the batch
    /// keeps its ID and is not recorded as handled, and the genuine message keeps its bit.
    function test_clearProcessedIds_RevertWhen_BatchContainsAClearedMessage() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        _clear(forged);
        _process(genuine, Carol);
        IBridge.Message memory otherForged = _deliverForged(_ID + 1);
        uint256 word = _word(taikoChainId, _ID);
        assertEq(word, _bit(_ID) | _bit(_ID + 1));

        IBridge.Message[] memory messages = new IBridge.Message[](2);
        messages[0] = otherForged;
        messages[1] = forged;
        _expectClearRevert(messages, Bridge.B_INVALID_STATUS.selector);
        messages[0] = forged;
        messages[1] = otherForged;
        _expectClearRevert(messages, Bridge.B_INVALID_STATUS.selector);

        assertEq(_word(taikoChainId, _ID), word, "bitmap word");
        _assertRecord(otherForged, IBridge.Status.NEW, true);
        assertFalse(_isCleared(otherForged));
        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertNotProcessable(genuine);

        // Without the repeat, the other forged message is released.
        _clear(otherForged);
        _assertRecord(otherForged, IBridge.Status.DONE, false);
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
    }

    /// @notice The record of a handled message is one entry of the mapping at slot 258, keyed by
    /// message hash, and nothing but a successful release writes it: not a release by someone
    /// else, on a running bridge, of an unprocessed ID or for another chain, and not
    /// `processMessage`.
    function test_clearProcessedIds_RecordsHandledMessageAtSlot258() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        bytes32 slot = keccak256(abi.encode(eBridge.hashMessage(forged), uint256(258)));
        assertEq(_clearedSlot(eBridge.hashMessage(forged)), slot);
        assertEq(vm.load(address(eBridge), slot), bytes32(0));

        // Refused releases leave the entry empty.
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(deployer);
        eBridge.clearProcessedIds(_one(forged), NO_EXPIRY);
        vm.expectRevert("Ownable: caller is not the owner");
        vm.prank(Emma);
        eBridge.clearProcessedIds(_one(forged), NO_EXPIRY);
        IBridge.Message[] memory batch = new IBridge.Message[](2);
        batch[0] = forged;
        batch[1] = _taikoMessage(_ID + 1, David);
        _expectClearRevert(batch, Bridge.B_INVALID_STATUS.selector);
        assertEq(vm.load(address(eBridge), slot), bytes32(0), "entry after refused releases");

        _clear(forged);
        assertEq(vm.load(address(eBridge), slot), bytes32(uint256(1)), "entry after the release");

        // Only that hash is recorded: not the genuine message under the same ID, before or after
        // it is processed, and not the mapping's own slot.
        bytes32 genuineSlot = _clearedSlot(eBridge.hashMessage(genuine));
        assertEq(vm.load(address(eBridge), genuineSlot), bytes32(0));
        _process(genuine, Carol);
        assertEq(vm.load(address(eBridge), genuineSlot), bytes32(0));
        assertEq(vm.load(address(eBridge), bytes32(CLEARED_MESSAGES_SLOT)), bytes32(0));
        assertEq(vm.load(address(eBridge), slot), bytes32(uint256(1)));
    }

    // ---------------------------------------------------------------
    // Effects
    // ---------------------------------------------------------------

    /// @notice Releasing the ID of a forged message records the message as handled, clears exactly
    /// its bit, records the message hash as DONE, emits both events, and writes nothing else. No
    /// Ether moves: what the forged message was paid is not taken back.
    function test_clearProcessedIds_ClearsTheBitAndMarksTheHashDone() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        bytes32 hash = eBridge.hashMessage(forged);
        uint256 bridgeBalance = address(eBridge).balance;
        _assertRecord(forged, IBridge.Status.NEW, true);

        _pause();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(taikoChainId, _ID, hash);
        vm.record();
        _clearWhilePaused(_one(forged));
        (, bytes32[] memory writes) = vm.accesses(address(eBridge));
        _unpause();

        assertEq(writes.length, 3, "bridge storage writes");
        assertEq(writes[0], _clearedSlot(hash), "first written slot");
        assertEq(writes[1], _wordSlot(taikoChainId, _ID), "second written slot");
        assertEq(writes[2], _statusSlot(hash), "third written slot");
        assertEq(_word(taikoChainId, _ID), 0, "bitmap word");
        assertEq(
            vm.load(address(eBridge), _statusSlot(hash)),
            bytes32(uint256(IBridge.Status.DONE)),
            "messageStatus slot"
        );
        _assertRecord(forged, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));
        assertEq(address(eBridge).balance, bridgeBalance, "bridge balance");
        assertEq(David.balance, VALUE);
    }

    /// @notice Releasing one ID leaves the other bits of its word, and the same ID of another
    /// source chain, as they were, down to the first and the last bit of the word.
    function test_clearProcessedIds_LeavesOtherBitsOfTheWordUntouched() public {
        uint64 otherChainId = _registerOtherSourceChain();
        IBridge.Message memory first = _deliverForged(256);
        IBridge.Message memory middle = _deliverForged(_ID);
        IBridge.Message memory last = _deliverForged(511);
        IBridge.Message memory fromOther = _taikoMessage(_ID, David);
        fromOther.srcChainId = otherChainId;
        _process(fromOther, Carol);
        assertEq(_word(taikoChainId, _ID), (uint256(1) << 255) | _bit(_ID) | 1);

        _clear(middle);
        assertEq(_word(taikoChainId, _ID), (uint256(1) << 255) | 1, "bitmap word");
        _assertRecord(middle, IBridge.Status.DONE, false);
        _assertRecord(first, IBridge.Status.NEW, true);
        _assertRecord(last, IBridge.Status.NEW, true);
        _assertRecord(fromOther, IBridge.Status.NEW, true);

        _clear(last);
        assertEq(_word(taikoChainId, _ID), 1, "bitmap word");
        _assertRecord(last, IBridge.Status.DONE, false);
        _assertRecord(first, IBridge.Status.NEW, true);

        _clear(first);
        assertEq(_word(taikoChainId, _ID), 0, "bitmap word");
        _assertRecord(first, IBridge.Status.DONE, false);

        // The other chain's word never changed.
        assertEq(_word(otherChainId, _ID), _bit(_ID), "other chain's bitmap word");
        _assertRecord(fromOther, IBridge.Status.NEW, true);
        assertFalse(_isCleared(fromOther));
    }

    /// @notice One call releases IDs across bitmap words and source chains, emitting both events
    /// for every message in order, and leaves the processed IDs it does not name alone.
    function test_clearProcessedIds_ReleasesBatchAcrossWordsAndSourceChains() public {
        uint64 otherChainId = _registerOtherSourceChain();
        IBridge.Message[] memory forged = new IBridge.Message[](6);
        forged[0] = _taikoMessage(_ID, David);
        forged[1] = _taikoMessage(_ID + 1, David);
        forged[2] = _taikoMessage(600, David);
        forged[3] = _taikoMessage(_ID, David);
        forged[3].srcChainId = otherChainId;
        forged[4] = _taikoMessage(0, David);
        forged[5] = _taikoMessage(type(uint64).max, David);
        for (uint256 i; i < forged.length; ++i) {
            assertEq(uint8(_process(forged[i], Carol)), uint8(IBridge.Status.DONE));
        }
        // A genuine message in the word of the first two.
        IBridge.Message memory genuine = _taikoMessage(_ID + 2, Zachary);
        _process(genuine, Carol);

        _pause();
        for (uint256 i; i < forged.length; ++i) {
            bytes32 hash = eBridge.hashMessage(forged[i]);
            vm.expectEmit();
            emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
            vm.expectEmit();
            emit Bridge.ProcessedIdCleared(forged[i].srcChainId, forged[i].id, hash);
        }
        _clearWhilePaused(forged);
        _unpause();

        for (uint256 i; i < forged.length; ++i) {
            _assertRecord(forged[i], IBridge.Status.DONE, false);
            assertTrue(_isCleared(forged[i]));
            _assertNotProcessable(forged[i]);
        }
        assertEq(_word(taikoChainId, _ID), _bit(_ID + 2), "word of the genuine message");
        assertEq(_word(taikoChainId, 600), 0);
        assertEq(_word(otherChainId, _ID), 0);
        assertEq(_word(taikoChainId, 0), 0);
        assertEq(_word(taikoChainId, type(uint64).max), 0);
        _assertRecord(genuine, IBridge.Status.NEW, true);
        assertFalse(_isCleared(genuine));
        _assertNotProcessable(genuine);
    }

    /// @notice Of two processed IDs that differ in a single bit, whichever of the 64 it is,
    /// releasing one leaves the other processed.
    /// @param _id The ID that is released.
    /// @param _bitIndex The index of the bit in which the other ID differs.
    function testFuzz_clearProcessedIds_ClearsOnlyTheGivenId(
        uint64 _id,
        uint8 _bitIndex
    )
        public
    {
        uint64 otherId = _id ^ (uint64(1) << (_bitIndex % 64));
        IBridge.Message memory forged = _deliverForged(_id);
        IBridge.Message memory other = _deliverForged(otherId);

        _clear(forged);

        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertRecord(other, IBridge.Status.NEW, true);
        assertTrue(_isCleared(forged));
        assertFalse(_isCleared(other));
        assertEq(_word(taikoChainId, otherId), _bit(otherId), "word of the other ID");
        if (_wordSlot(taikoChainId, _id) != _wordSlot(taikoChainId, otherId)) {
            assertEq(_word(taikoChainId, _id), 0, "word of the released ID");
        }
        _assertNotProcessable(forged);
        _assertNotProcessable(other);
    }

    // ---------------------------------------------------------------
    // Recovery
    // ---------------------------------------------------------------

    /// @notice The recovery the function is for: a forged message took an ID, which blocks the
    /// genuine message under that ID. After the release the genuine message is processed, and the
    /// forged message cannot be processed again, neither while the ID is free nor afterwards.
    function test_clearProcessedIds_GenuineMessageIsProcessedAndForgedOneIsNot() public {
        IBridge.Message memory forged = _taikoMessage(_ID, David);
        forged.value = 5 ether;
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        uint256 bridgeBalance = address(eBridge).balance;

        assertEq(uint8(_process(forged, Carol)), uint8(IBridge.Status.DONE));
        assertEq(David.balance, 5 ether);

        // The genuine message is turned away: the ID is taken.
        _assertNotProcessable(genuine);
        assertEq(Zachary.balance, 0);

        _clear(forged);
        assertFalse(eBridge.paused());
        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertRecord(genuine, IBridge.Status.NEW, false);

        // The ID is free again, and the forged message still cannot take it a second time.
        _assertNotProcessable(forged);
        _assertNotRetriableOrFailable(forged);
        _assertRecord(genuine, IBridge.Status.NEW, false);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(eBridge.hashMessage(genuine), IBridge.Status.DONE);
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));

        assertEq(Zachary.balance, VALUE);
        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertRecord(forged, IBridge.Status.DONE, true);
        _assertNotProcessable(genuine);
        _assertNotProcessable(forged);
        assertEq(David.balance, 5 ether);
        assertEq(address(eBridge).balance, bridgeBalance - 5 ether - VALUE);
    }

    /// @notice What `getMessageStatus` reports through the recovery. While the forged message
    /// holds the ID, the genuine message under that ID reads DONE although it was never processed.
    /// After the release the forged message reads DONE, by the entry of its hash, and the genuine
    /// one reads NEW, and then DONE once it is processed.
    function test_getMessageStatus_ForgedReadsDoneAndGenuineReadsNewAfterClearProcessedIds()
        public
    {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        bytes32 forgedHash = eBridge.hashMessage(forged);
        bytes32 genuineHash = eBridge.hashMessage(genuine);

        // Both read DONE off the same bit, and neither has a status entry.
        assertEq(uint8(eBridge.getMessageStatus(forged)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(genuine)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.messageStatus(forgedHash)), uint8(IBridge.Status.NEW));
        assertEq(uint8(eBridge.messageStatus(genuineHash)), uint8(IBridge.Status.NEW));

        _clear(forged);

        assertEq(uint8(eBridge.getMessageStatus(forged)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.messageStatus(forgedHash)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(genuine)), uint8(IBridge.Status.NEW));
        assertFalse(_isMarked(taikoChainId, _ID));

        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));

        assertEq(uint8(eBridge.getMessageStatus(genuine)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.messageStatus(genuineHash)), uint8(IBridge.Status.NEW));
        assertEq(uint8(eBridge.getMessageStatus(forged)), uint8(IBridge.Status.DONE));
        assertTrue(_isMarked(taikoChainId, _ID));
    }

    /// @notice A forged message that was left RETRIABLE holds its value in the bridge and could
    /// still be retried. Releasing its ID moves its status entry from RETRIABLE to DONE, so it can
    /// be neither retried nor failed nor processed afterwards, and its value stays in the bridge.
    function test_clearProcessedIds_ForgedRetriableMessageCannotBeRetriedOrFailed() public {
        IBridge.Message memory forged = _taikoMessage(_ID, address(rejectingRecipient));
        forged.value = 5 ether;
        bytes32 hash = eBridge.hashMessage(forged);
        assertEq(uint8(_process(forged, Carol)), uint8(IBridge.Status.RETRIABLE));
        _assertRecord(forged, IBridge.Status.RETRIABLE, true);
        uint256 bridgeBalance = address(eBridge).balance;

        _pause();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(taikoChainId, _ID, hash);
        _clearWhilePaused(_one(forged));
        _unpause();
        _assertRecord(forged, IBridge.Status.DONE, false);

        // The recipient would accept the Ether now, so only the records stand in the way.
        rejectingRecipient.setRejecting(false);
        _assertNotRetriableOrFailable(forged);
        _assertNotProcessable(forged);
        assertEq(address(rejectingRecipient).balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);

        // The genuine message under the ID is processed.
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotRetriableOrFailable(forged);
        _assertNotProcessable(forged);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    /// @notice A forged message that a retry already delivered has its hash recorded as DONE and
    /// still holds its ID. Releasing the ID works for it as well, and lets the genuine message in.
    function test_clearProcessedIds_ReleasesIdOfForgedMessageDeliveredByRetry() public {
        IBridge.Message memory forged = _taikoMessage(_ID, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(forged);
        _process(forged, Carol);
        rejectingRecipient.setRejecting(false);
        vm.prank(Carol);
        eBridge.retryMessage(forged, false);
        _assertRecord(forged, IBridge.Status.DONE, true);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        _assertNotProcessable(genuine);

        _pause();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(taikoChainId, _ID, hash);
        _clearWhilePaused(_one(forged));
        _unpause();

        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertNotProcessable(forged);
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        assertEq(address(rejectingRecipient).balance, VALUE);
    }

    /// @notice The recovery as the runbook has it: the pauser stops the bridge, the owner releases
    /// the forged IDs and verifies the outcome, a `ProcessedIdCleared` event, the forged hash
    /// marked DONE and the genuine message reading NEW, and only after the bridge is unpaused is
    /// the genuine message processed.
    function test_clearProcessedIds_WorksWhilePaused() public {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        bytes32 forgedHash = eBridge.hashMessage(forged);

        vm.prank(Emma);
        eBridge.pause();

        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(taikoChainId, _ID, forgedHash);
        _clearWhilePaused(_one(forged));
        assertTrue(eBridge.paused());
        assertEq(uint8(eBridge.messageStatus(forgedHash)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(genuine)), uint8(IBridge.Status.NEW));
        assertFalse(_isMarked(taikoChainId, _ID));

        // Nothing is processed between the release and its verification.
        _expectProcessRevert(
            genuine, Carol, FAKE_PROOF, EssentialContract.INVALID_PAUSE_STATUS.selector
        );
        _expectProcessRevert(
            forged, Carol, FAKE_PROOF, EssentialContract.INVALID_PAUSE_STATUS.selector
        );
        assertEq(Zachary.balance, 0);

        _unpause();
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(forged);
    }

    // ---------------------------------------------------------------
    // Hazards of a wrong call
    // ---------------------------------------------------------------

    /// @notice HAZARD, pinned so that it is not mistaken for safe: releasing an ID that a genuine,
    /// delivered message took lets that message be processed a second time.
    /// @dev The bitmap does not record which message took an ID. Here the genuine message took it
    /// and the owner releases it with another message under that ID, taken for a forged one. The
    /// call is accepted, marks the hash of a message that was never processed, and leaves the
    /// delivered message with no record at all: its signal still verifies, so it is paid again.
    /// The message passed must be the one in the `MessageProcessed` event of the transaction that
    /// took the ID. The once-only rule does not help here: the mistaken message was never passed
    /// before.
    function test_clearProcessedIds_Hazard_ReleasingIdOfGenuineDeliveredMessagePaysItTwice()
        public
    {
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(genuine);
        uint256 bridgeBalance = address(eBridge).balance;

        // Not the message that took the ID, and never processed.
        IBridge.Message memory mistaken = _copy(genuine);
        mistaken.to = David;
        _clear(mistaken);
        _assertRecord(mistaken, IBridge.Status.DONE, false);
        _assertRecord(genuine, IBridge.Status.NEW, false);

        // The delivered message is accepted again and paid out again.
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");

        // Only now is it recorded again.
        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertNotProcessable(genuine);
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: passing the genuine message
    /// from the source chain, instead of the forged message that took its ID, turns the recovery
    /// upside down. The genuine message can never be processed, and the forged one can be
    /// processed again.
    /// @dev The message passed is the one whose hash is marked DONE. The forged message keeps an
    /// empty status entry and finds the ID free.
    function test_clearProcessedIds_Hazard_PassingTheGenuineMessageBlocksItAndReopensTheForgedOne()
        public
    {
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        uint256 bridgeBalance = address(eBridge).balance;

        _clear(genuine);
        _assertRecord(genuine, IBridge.Status.DONE, false);
        _assertRecord(forged, IBridge.Status.NEW, false);

        // The genuine message is locked out for good.
        _assertNotProcessable(genuine);
        _assertNotRetriableOrFailable(genuine);
        assertEq(Zachary.balance, 0);

        // The forged message is accepted a second time.
        assertEq(uint8(_process(forged, Carol)), uint8(IBridge.Status.DONE));
        assertEq(David.balance, 2 * VALUE, "forged message paid twice");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);

        // Releasing the ID with the right message afterwards stops the forged one, and the
        // genuine message stays locked out.
        _clear(forged);
        _assertNotProcessable(forged);
        _assertNotProcessable(genuine);
        assertEq(Zachary.balance, 0);
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: a release that was sent with
    /// one field of the forged message wrong must not be corrected by sending it again with the
    /// right message. If the genuine message has been delivered in between, the corrected release
    /// clears the genuine message's bit, and the genuine message is paid a second time.
    /// @dev The first release is accepted because the ID is marked, and it records the hash of the
    /// message it was given, not the forged one's. The once-only rule therefore does not cover the
    /// forged message, and the bitmap cannot tell that the ID has changed hands. The repair is
    /// `invalidateMessages`, see `Bridge2_invalidateMessages.t.sol`.
    function test_clearProcessedIds_Hazard_CorrectedReleaseAfterGenuineDeliveryPaysItTwice()
        public
    {
        // (a) The forged message takes the ID.
        IBridge.Message memory forged = _deliverForged(_ID);
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);

        // (b) The release names the forged message with one field wrong. It is accepted, and
        // marks the hash it was given.
        IBridge.Message memory wrong = _copy(forged);
        wrong.gasLimit += 1;
        _clear(wrong);
        _assertRecord(wrong, IBridge.Status.DONE, false);
        _assertRecord(forged, IBridge.Status.NEW, false);
        assertTrue(_isCleared(wrong));
        assertFalse(_isCleared(forged));

        // (c) The genuine message is delivered and takes the ID.
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertNotProcessable(genuine);
        uint256 bridgeBalance = address(eBridge).balance;

        // (d) The owner sends the release again, with the right message this time. It is
        // accepted: this message was never passed, and its ID is marked, by the genuine message.
        _clear(forged);
        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertRecord(genuine, IBridge.Status.NEW, false);

        // The delivered message is accepted again and paid out again.
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Hands the bridge to a real `DelegateController`, which executes the batches that
    /// `_daoController` sends it from Taiko in a bridge message. From then on the bridge's owner
    /// is a contract that acts from inside the bridge's own message execution.
    /// @return controller_ The controller, now the owner of the bridge.
    function _handBridgeToController() private returns (DelegateController controller_) {
        controller_ = DelegateController(
            payable(deploy({
                    name: "",
                    impl: address(
                        new DelegateController(taikoChainId, address(eBridge), _daoController)
                    ),
                    data: abi.encodeCall(DelegateController.init, ())
                }))
        );
        vm.prank(deployer);
        eBridge.transferOwnership(address(controller_));
        controller_.acceptOwnershipOf(address(eBridge));
        assertEq(eBridge.owner(), address(controller_));
    }

    /// @dev Builds the message that makes the controller execute a batch of actions.
    /// @param _id The message ID.
    /// @param _controller The controller that owns the bridge.
    /// @param _actions The actions.
    /// @return message_ The message.
    function _ownerMessage(
        uint64 _id,
        DelegateController _controller,
        Controller.Action[] memory _actions
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_ = _taikoMessage(_id, address(_controller));
        message_.value = 0;
        message_.gasLimit = 5_000_000;
        message_.from = _daoController;
        message_.srcOwner = _daoController;
        // Execution ID zero: the batch may run in any order.
        message_.data = abi.encodeCall(
            DelegateController.onMessageInvocation,
            (abi.encodePacked(uint64(0), abi.encode(_actions)))
        );
    }

    /// @dev The owner's recovery batch: the single call to `clearProcessedIds`, with no pause
    /// around it.
    /// @param _forged The forged message whose ID is released.
    /// @return actions_ The one action.
    function _releaseActions(IBridge.Message memory _forged)
        private
        view
        returns (Controller.Action[] memory actions_)
    {
        actions_ = new Controller.Action[](1);
        actions_[0] = Controller.Action({
            target: address(eBridge),
            value: 0,
            data: abi.encodeCall(Bridge.clearProcessedIds, (_one(_forged), NO_EXPIRY))
        });
    }

    /// @dev Builds a message from Taiko that carries 1 ether to a recipient which calls back into
    /// the bridge while it is invoked.
    /// @param _id The message ID.
    /// @param _recipient The recipient.
    /// @return message_ The message.
    function _recipientMessage(
        uint64 _id,
        MessageReceiver_CallingBridge _recipient
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_ = _taikoMessage(_id, address(_recipient));
        // Room for the recipient's bookkeeping, which creates storage slots, under the current gas
        // schedule and under Amsterdam's state gas.
        message_.gasLimit = 5_000_000;
        message_.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, (""));
    }

    /// @dev Asserts that a contract sent the expected number of calls to the bridge and that the
    /// bridge refused every one of them as reentrant.
    /// @param _caller The contract that called the bridge.
    /// @param _count The number of calls it is expected to have sent.
    function _assertRefusedAsReentrant(
        MessageReceiver_CallingBridge _caller,
        uint256 _count
    )
        private
        view
    {
        assertEq(_caller.callCount(), _count, "calls sent to the bridge");
        for (uint256 i; i < _count; ++i) {
            (bool succeeded, bytes memory returndata) = _caller.outcome(i);
            assertFalse(succeeded, "call accepted");
            assertEq(
                returndata,
                abi.encodeWithSelector(EssentialContract.REENTRANT_CALL.selector),
                "returndata"
            );
        }
    }

    /// @dev Asserts that the bridge is not paused and has emitted neither `Paused` nor `Unpaused`
    /// in the logs recorded since `vm.recordLogs()`.
    function _assertNeverPaused() private {
        assertFalse(eBridge.paused(), "bridge paused");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(eBridge)) continue;
            assertTrue(logs[i].topics[0] != EssentialContract.Paused.selector, "bridge was paused");
            assertTrue(
                logs[i].topics[0] != EssentialContract.Unpaused.selector, "bridge was unpaused"
            );
        }
    }
}
