// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";

/// @title TestBridge2_invalidateMessages
/// @notice `invalidateMessages`, with which the owner marks message hashes DONE, so that the
/// messages can never be processed, retried or failed. It does what `init3` does, at any time and
/// as often as needed, and it is the repair for a `clearProcessedIds` call that was sent with a
/// message that is not exactly the forged one: such a release frees the forged message's ID and
/// leaves the forged message's own hash unmarked.
/// @dev The fixture's signal service accepts every proof, so every message here verifies and only
/// the bridge's own records hold one back. David receives the forged payouts, Zachary the genuine
/// ones.
/// @dev The tests whose name contains `Hazard` pin what the function does not protect against.
/// They document behaviour to avoid, not behaviour to rely on.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_invalidateMessages is TestBridge2BitmapBase {
    /// @dev A message ID in the second bitmap word, away from both of its ends.
    uint64 private constant _ID = 300;

    /// @dev The bridge gets a pauser, who may pause it and must not be able to mark messages.
    /// @return The pauser, Emma.
    function getPauser() internal view override returns (address) {
        return Emma;
    }

    // ---------------------------------------------------------------
    // Access and input checks
    // ---------------------------------------------------------------

    /// @notice Only the owner may mark messages, whether the bridge is paused or not: not the
    /// pauser, not the owner or the recipient of a message, not a relayer.
    function test_invalidateMessages_RevertWhen_CallerIsNotOwner() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        bytes32[] memory hashes = _oneHash(eBridge.hashMessage(message));
        assertEq(eBridge.pauser(), Emma);
        assertEq(eBridge.owner(), deployer);

        address[5] memory callers = [Emma, Bob, Zachary, Carol, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            eBridge.invalidateMessages(hashes);
        }

        vm.prank(Emma);
        eBridge.pause();
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            eBridge.invalidateMessages(hashes);
        }
        _unpause();

        // The message is untouched and still processable.
        _assertRecord(message, IBridge.Status.NEW, false);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice An empty list is rejected.
    function test_invalidateMessages_RevertWhen_NoHashes() public {
        vm.expectRevert(Bridge.B_INVALID_VALUE.selector);
        vm.prank(deployer);
        eBridge.invalidateMessages(new bytes32[](0));
    }

    // ---------------------------------------------------------------
    // Effects
    // ---------------------------------------------------------------

    /// @notice Every listed hash ends up DONE, whatever it was before, and the event is emitted
    /// for each one in order: a message the bridge has never seen, one delivered on the bitmap,
    /// one left RETRIABLE, one that was failed and one that a retry delivered. The IDs the
    /// messages hold in the bitmap stay as they were, and no Ether moves.
    function test_invalidateMessages_MarksHashesDoneWhateverTheirStatus() public {
        IBridge.Message[] memory messages = new IBridge.Message[](5);
        messages[0] = _taikoMessage(_ID, Zachary);
        messages[1] = _taikoMessage(_ID + 1, Zachary);
        messages[2] = _taikoMessage(_ID + 2, address(rejectingRecipient));
        messages[3] = _taikoMessage(_ID + 3, address(rejectingRecipient));
        messages[4] = _taikoMessage(_ID + 4, address(rejectingRecipient));

        // Never presented, delivered, RETRIABLE, FAILED, and DONE by a retry.
        assertEq(uint8(_process(messages[1], Carol)), uint8(IBridge.Status.DONE));
        for (uint256 i = 2; i < 5; ++i) {
            assertEq(uint8(_process(messages[i], Carol)), uint8(IBridge.Status.RETRIABLE));
        }
        vm.prank(messages[3].destOwner);
        eBridge.failMessage(messages[3]);
        rejectingRecipient.setRejecting(false);
        vm.prank(Carol);
        eBridge.retryMessage(messages[4], false);
        rejectingRecipient.setRejecting(true);

        IBridge.Status[5] memory before = [
            IBridge.Status.NEW,
            IBridge.Status.NEW,
            IBridge.Status.RETRIABLE,
            IBridge.Status.FAILED,
            IBridge.Status.DONE
        ];
        bool[5] memory marked = [false, true, true, true, true];
        bytes32[] memory hashes = new bytes32[](5);
        for (uint256 i; i < 5; ++i) {
            hashes[i] = eBridge.hashMessage(messages[i]);
            _assertRecord(messages[i], before[i], marked[i]);
        }
        uint256 word = _word(taikoChainId, _ID);
        uint256 bridgeBalance = address(eBridge).balance;

        for (uint256 i; i < 5; ++i) {
            vm.expectEmit();
            emit IBridge.MessageStatusChanged(hashes[i], IBridge.Status.DONE);
        }
        vm.prank(deployer);
        eBridge.invalidateMessages(hashes);

        for (uint256 i; i < 5; ++i) {
            _assertRecord(messages[i], IBridge.Status.DONE, marked[i]);
            assertFalse(_isCleared(messages[i]));
        }
        assertEq(_word(taikoChainId, _ID), word, "bitmap word");
        assertEq(address(eBridge).balance, bridgeBalance, "bridge balance");

        // The failure signal of the failed message was sent before and is still there.
        assertTrue(
            eSignalService.isSignalSent(address(eBridge), eBridge.signalForFailedMessage(hashes[3]))
        );
    }

    /// @notice The call writes one `messageStatus` entry per hash and nothing else: no bitmap word
    /// and no entry of the mapping that records released messages, neither of which it reads.
    /// A hash listed twice is written twice.
    function test_invalidateMessages_WritesOnlyTheStatusEntries() public {
        IBridge.Message memory unseen = _taikoMessage(_ID, Zachary);
        IBridge.Message memory delivered = _taikoMessage(_ID + 1, Zachary);
        IBridge.Message memory parked = _taikoMessage(_ID + 2, address(rejectingRecipient));
        _process(delivered, Carol);
        _process(parked, Carol);
        uint256 word = _word(taikoChainId, _ID);
        assertEq(word, _bit(_ID + 1) | _bit(_ID + 2));

        bytes32[] memory hashes = new bytes32[](4);
        hashes[0] = eBridge.hashMessage(unseen);
        hashes[1] = eBridge.hashMessage(delivered);
        hashes[2] = eBridge.hashMessage(parked);
        hashes[3] = hashes[0];

        vm.record();
        vm.prank(deployer);
        eBridge.invalidateMessages(hashes);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(eBridge));

        assertEq(writes.length, hashes.length, "bridge storage writes");
        for (uint256 i; i < hashes.length; ++i) {
            assertEq(writes[i], _statusSlot(hashes[i]), "written slot");
            assertFalse(_contains(reads, _clearedSlot(hashes[i])), "released-message entry read");
        }
        assertFalse(_contains(reads, _wordSlot(taikoChainId, _ID)), "bitmap word read");

        assertEq(_word(taikoChainId, _ID), word, "bitmap word");
        _assertRecord(unseen, IBridge.Status.DONE, false);
        _assertRecord(delivered, IBridge.Status.DONE, true);
        _assertRecord(parked, IBridge.Status.DONE, true);
        assertFalse(_isCleared(unseen));
        assertFalse(_isCleared(delivered));
        assertFalse(_isCleared(parked));
    }

    /// @notice For any list of hashes: every one of them is DONE afterwards, and the call wrote
    /// exactly their `messageStatus` entries, in order.
    /// @param _hashes The hashes to mark.
    function testFuzz_invalidateMessages_MarksEveryHashAndWritesNothingElse(bytes32[] memory _hashes)
        public
    {
        vm.assume(_hashes.length != 0);

        vm.record();
        vm.prank(deployer);
        eBridge.invalidateMessages(_hashes);
        (, bytes32[] memory writes) = vm.accesses(address(eBridge));

        assertEq(writes.length, _hashes.length, "bridge storage writes");
        for (uint256 i; i < _hashes.length; ++i) {
            assertEq(writes[i], _statusSlot(_hashes[i]), "written slot");
            assertEq(uint8(eBridge.messageStatus(_hashes[i])), uint8(IBridge.Status.DONE));
            assertEq(
                vm.load(address(eBridge), _clearedSlot(_hashes[i])), bytes32(0), "released entry"
            );
        }
    }

    /// @notice The function is not tied to the pause state: the owner marks messages on a running
    /// bridge and on a paused one, and the bridge stays as it was.
    function test_invalidateMessages_WorksWhetherOrNotTheBridgeIsPaused() public {
        IBridge.Message memory first = _taikoMessage(_ID, Zachary);
        IBridge.Message memory second = _taikoMessage(_ID + 1, Zachary);

        assertFalse(eBridge.paused());
        _invalidate(eBridge.hashMessage(first));
        assertFalse(eBridge.paused());
        _assertRecord(first, IBridge.Status.DONE, false);

        vm.prank(Emma);
        eBridge.pause();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(eBridge.hashMessage(second), IBridge.Status.DONE);
        _invalidate(eBridge.hashMessage(second));
        assertTrue(eBridge.paused());
        _unpause();

        _assertRecord(second, IBridge.Status.DONE, false);
        _assertNotProcessable(first);
        _assertNotProcessable(second);
        assertEq(Zachary.balance, 0);
    }

    /// @notice Unlike `init3`, which runs once per contract, the function can be called after
    /// `init3` and again after itself, including for a hash that is marked already.
    function test_invalidateMessages_CanBeCalledAfterInit3AndRepeatedly() public {
        bytes32 first = eBridge.hashMessage(_taikoMessage(_ID, Zachary));
        bytes32 second = eBridge.hashMessage(_taikoMessage(_ID + 1, Zachary));
        bytes32 third = eBridge.hashMessage(_taikoMessage(_ID + 2, Zachary));

        vm.prank(deployer);
        eBridge.init3(_oneHash(first));
        vm.expectRevert("Initializable: contract is already initialized");
        vm.prank(deployer);
        eBridge.init3(_oneHash(second));
        assertEq(uint8(eBridge.messageStatus(second)), uint8(IBridge.Status.NEW));

        _invalidate(second);
        assertEq(uint8(eBridge.messageStatus(second)), uint8(IBridge.Status.DONE));

        bytes32[] memory hashes = new bytes32[](3);
        hashes[0] = first;
        hashes[1] = second;
        hashes[2] = third;
        for (uint256 i; i < hashes.length; ++i) {
            vm.expectEmit();
            emit IBridge.MessageStatusChanged(hashes[i], IBridge.Status.DONE);
        }
        vm.prank(deployer);
        eBridge.invalidateMessages(hashes);

        for (uint256 i; i < hashes.length; ++i) {
            assertEq(uint8(eBridge.messageStatus(hashes[i])), uint8(IBridge.Status.DONE));
        }
    }

    // ---------------------------------------------------------------
    // What a marked message can no longer do
    // ---------------------------------------------------------------

    /// @notice A message whose hash was marked before the bridge ever saw it cannot be processed,
    /// retried or failed. Only that hash is affected: the message's ID stays free, and another
    /// message under the same ID is processed as usual.
    function test_invalidateMessages_MarkedMessageCannotBeProcessed() public {
        IBridge.Message memory marked = _taikoMessage(_ID, David);
        IBridge.Message memory other = _taikoMessage(_ID, Zachary);
        uint256 bridgeBalance = address(eBridge).balance;

        _invalidate(eBridge.hashMessage(marked));
        _assertRecord(marked, IBridge.Status.DONE, false);
        _assertRecord(other, IBridge.Status.NEW, false);

        _assertNotProcessable(marked);
        _assertNotRetriableOrFailable(marked);
        assertEq(David.balance, 0);

        assertEq(uint8(_process(other, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(marked);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);
    }

    /// @notice A RETRIABLE message holds its value in the bridge and could be retried by anyone or
    /// failed by its owner. Once its hash is marked it can be neither, even when its recipient
    /// would accept the Ether, and the value stays in the bridge.
    function test_invalidateMessages_MarkedRetriableMessageCannotBeRetriedOrFailed() public {
        IBridge.Message memory parked = _taikoMessage(_ID, address(rejectingRecipient));
        assertEq(uint8(_process(parked, Carol)), uint8(IBridge.Status.RETRIABLE));
        _assertRecord(parked, IBridge.Status.RETRIABLE, true);
        uint256 bridgeBalance = address(eBridge).balance;

        // Before the call, the message can be retried and failed: the snapshot is taken back.
        uint256 snapshot = vm.snapshotState();
        rejectingRecipient.setRejecting(false);
        vm.prank(Carol);
        eBridge.retryMessage(parked, false);
        assertEq(address(rejectingRecipient).balance, VALUE);
        assertTrue(vm.revertToState(snapshot));
        vm.prank(parked.destOwner);
        eBridge.failMessage(parked);
        assertTrue(vm.revertToState(snapshot));
        _assertRecord(parked, IBridge.Status.RETRIABLE, true);

        _invalidate(eBridge.hashMessage(parked));
        _assertRecord(parked, IBridge.Status.DONE, true);

        rejectingRecipient.setRejecting(false);
        _assertNotRetriableOrFailable(parked);
        _assertNotProcessable(parked);
        assertEq(address(rejectingRecipient).balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    // ---------------------------------------------------------------
    // Repair of a release sent with the wrong message
    // ---------------------------------------------------------------

    /// @notice The repair, made before the genuine message arrives. A release was sent with one
    /// field of the forged message wrong: the forged message's ID is free and its own hash is not
    /// marked, so it could be processed again. The owner marks the forged hash with
    /// `invalidateMessages`, which touches neither the bitmap nor the record of released messages.
    /// The forged message can then be neither processed nor retried nor failed, and the genuine
    /// message is delivered exactly once.
    function test_invalidateMessages_RepairsReleaseSentWithTheWrongMessage() public {
        (IBridge.Message memory forged, IBridge.Message memory wrong) = _releaseWithOneFieldWrong();
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        bytes32 forgedHash = eBridge.hashMessage(forged);
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(forgedHash, IBridge.Status.DONE);
        vm.record();
        _invalidate(forgedHash);
        (, bytes32[] memory writes) = vm.accesses(address(eBridge));

        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _statusSlot(forgedHash), "written slot");
        assertEq(_word(taikoChainId, _ID), 0, "bitmap word");
        assertFalse(_isCleared(forged));
        assertTrue(_isCleared(wrong));
        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertRecord(genuine, IBridge.Status.NEW, false);

        // The forged message is shut out while the ID is free...
        _assertNotProcessable(forged);
        _assertNotRetriableOrFailable(forged);

        // ...the genuine message is delivered, once...
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertNotProcessable(genuine);

        // ...and the forged and the mistaken message stay shut out afterwards.
        _assertNotProcessable(forged);
        _assertNotRetriableOrFailable(forged);
        _assertNotProcessable(wrong);
        assertEq(David.balance, VALUE);
        assertEq(Zachary.balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);
    }

    /// @notice The repair, made after the genuine message was delivered, which is when sending the
    /// release again with the right message would clear the genuine message's bit. Marking the
    /// forged hash leaves that bit set: the genuine message stays delivered exactly once, and the
    /// forged message can be neither processed nor retried nor failed.
    function test_invalidateMessages_RepairAfterGenuineDeliveryKeepsTheGenuineMessagesBit() public {
        (IBridge.Message memory forged, IBridge.Message memory wrong) = _releaseWithOneFieldWrong();
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);
        bytes32 forgedHash = eBridge.hashMessage(forged);

        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        uint256 bridgeBalance = address(eBridge).balance;

        vm.record();
        _invalidate(forgedHash);
        (, bytes32[] memory writes) = vm.accesses(address(eBridge));

        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _statusSlot(forgedHash), "written slot");
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        assertFalse(_isCleared(forged));
        assertFalse(_isCleared(genuine));
        assertTrue(_isCleared(wrong));
        _assertRecord(forged, IBridge.Status.DONE, true);
        _assertRecord(genuine, IBridge.Status.NEW, true);

        _assertNotProcessable(genuine);
        _assertNotProcessable(forged);
        _assertNotRetriableOrFailable(forged);
        assertEq(Zachary.balance, VALUE);
        assertEq(David.balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    // ---------------------------------------------------------------
    // Hazards
    // ---------------------------------------------------------------

    /// @notice HAZARD, pinned so that it is not mistaken for safe: marking the forged hash does
    /// not record the forged message as released. If the owner passes the forged message to
    /// `clearProcessedIds` after the repair and after the genuine message was delivered, the call
    /// is still accepted, clears the genuine message's bit and lets it be paid a second time.
    /// @dev `invalidateMessages` does not write the record that makes `clearProcessedIds` refuse
    /// a message, and a DONE status does not make it refuse one either. After the repair the
    /// forged message must never be passed to `clearProcessedIds`.
    function test_invalidateMessages_Hazard_DoesNotStopALaterReleaseWithTheForgedMessage() public {
        (IBridge.Message memory forged,) = _releaseWithOneFieldWrong();
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);

        _invalidate(eBridge.hashMessage(forged));
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(genuine);
        uint256 bridgeBalance = address(eBridge).balance;

        // The repaired message, passed to the release all the same.
        _clear(forged);
        _assertRecord(genuine, IBridge.Status.NEW, false);

        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: marking the hash of a genuine
    /// message that has not been delivered locks it out for good. It can be neither processed nor
    /// retried nor failed, so no failure signal lets its sender recall it either, and the bridge
    /// has no function that takes the mark back.
    function test_invalidateMessages_Hazard_MarkingAnUndeliveredGenuineMessageLocksItOut() public {
        IBridge.Message memory genuine = _taikoMessage(_ID, Zachary);

        _invalidate(eBridge.hashMessage(genuine));

        _assertNotProcessable(genuine);
        _assertNotRetriableOrFailable(genuine);
        assertEq(Zachary.balance, 0);

        // Marking it again changes nothing, and releasing its ID is refused: the ID was never
        // taken.
        _invalidate(eBridge.hashMessage(genuine));
        _expectClearRevert(genuine, Bridge.B_INVALID_STATUS.selector);
        _assertRecord(genuine, IBridge.Status.DONE, false);
        _assertNotProcessable(genuine);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev A forged message takes `_ID`, and the owner releases the ID with a copy of the forged
    /// message that has one field wrong. The release is accepted: it frees the ID, marks the hash
    /// of the copy, and leaves the forged message's own hash unmarked.
    /// @return forged_ The forged message.
    /// @return wrong_ The message the release was sent with.
    function _releaseWithOneFieldWrong()
        private
        returns (IBridge.Message memory forged_, IBridge.Message memory wrong_)
    {
        forged_ = _deliverForged(_ID);
        wrong_ = _copy(forged_);
        wrong_.gasLimit += 1;

        _clear(wrong_);

        _assertRecord(wrong_, IBridge.Status.DONE, false);
        _assertRecord(forged_, IBridge.Status.NEW, false);
        assertTrue(_isCleared(wrong_));
        assertFalse(_isCleared(forged_));
    }
}
