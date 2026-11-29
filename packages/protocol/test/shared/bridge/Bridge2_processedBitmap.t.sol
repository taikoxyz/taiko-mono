// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { LibAddress } from "src/shared/libs/LibAddress.sol";

/// @title ClaimGasMeter
/// @notice A relayer that has a message delivered and reports the gas the `processMessage` call
/// consumed, as its caller sees it: the gas left before the call minus the gas left after it.
/// @custom:security-contact security@taiko.xyz
contract ClaimGasMeter {
    /// @notice Processes a message without a proof and requires it to be delivered.
    /// @param _bridge The bridge.
    /// @param _message The message.
    /// @return gasUsed_ The gas the `processMessage` call consumed.
    function claim(
        Bridge _bridge,
        IBridge.Message calldata _message
    )
        external
        returns (uint256 gasUsed_)
    {
        uint256 gasBefore = gasleft();
        (IBridge.Status status,) = _bridge.processMessage(_message, "");
        gasUsed_ = gasBefore - gasleft();
        require(status == IBridge.Status.DONE, NOT_DELIVERED());
    }

    error NOT_DELIVERED();
}

/// @title TestBridge2_processedBitmap
/// @notice How `processMessage` records a received message: one bit in a bitmap word that 256
/// message IDs of a source chain share, plus a `messageStatus` entry only when the message is left
/// RETRIABLE. Covers the record itself, replays, the independence of IDs, the `getMessageStatus`
/// view, the gas a claim saves and the relayer fee.
/// @dev `Bridge2_processedBitmapBinding.t.sol` attacks the ID-keyed record with messages that
/// reuse a processed ID, `Bridge2_processedBitmapUpgrade.t.sol` covers records the bitmap did not
/// write, `Bridge2_processedBitmapLegacy.t.sol` upgrades a proxy from the implementation deployed
/// before the bitmap, `Bridge2_upgradeFloor.t.sol` covers the refused way back,
/// `Bridge2_processedBitmapLifecycle.t.sol` runs the bitmap between two real bridges,
/// `Bridge2_clearProcessedIds.t.sol` covers the owner's recovery function, and
/// `Bridge2_invalidateMessages.t.sol` the marking of message hashes.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmap is TestBridge2BitmapBase {
    /// @dev A message ID in the second bitmap word, away from both of its ends.
    uint64 private constant _ID = 300;

    /// @dev The slot that holds `Bridge.nextMessageId`, see `Bridge_Layout.sol`.
    uint256 private constant _NEXT_MESSAGE_ID_SLOT = 251;

    /// @dev The number of steps of the reference-model fuzz test.
    uint256 private constant _FUZZ_STEPS = 32;

    /// @dev Reference model: the bitmap words a correct bridge holds, by source chain and word.
    mapping(uint64 srcChainId => mapping(uint256 wordIndex => uint256 bits)) private _modelWords;

    /// @dev Reference model: the `messageStatus` entry a correct bridge holds for a message hash.
    mapping(bytes32 msgHash => IBridge.Status status) private _modelStatus;

    /// @dev Reference model: the message hashes a correct bridge has handled, by releasing an ID
    /// for them or by marking them through `invalidateMessages`, and refuses to release an ID for
    /// again.
    mapping(bytes32 msgHash => bool cleared) private _modelCleared;

    /// @dev Reference model: the Ether a correct bridge has paid out to message recipients.
    uint256 private _modelPaid;

    // ---------------------------------------------------------------
    // Delivered on the first try
    // ---------------------------------------------------------------

    /// @notice A message delivered by its `processMessage` call sets exactly its bit and writes
    /// nothing else: no `messageStatus` entry is created, and both events are emitted as before.
    function test_processMessage_DeliveredMessageSetsOnlyItsBit() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        bytes32 hash = eBridge.hashMessage(message);
        // The location of the bit, spelled out: word 1 of Taiko's words, in the mapping at slot
        // 257, bit 300 - 256 = 44.
        bytes32 wordSlot =
            keccak256(abi.encode(uint256(1), keccak256(abi.encode(uint256(taikoChainId), 257))));
        assertEq(_wordSlot(taikoChainId, _ID), wordSlot);
        assertEq(_bit(_ID), uint256(1) << 44);
        // The message carries no fee, so no gas is measured.
        Bridge.ProcessingStats memory stats;
        stats.processedByRelayer = true;
        _assertRecord(message, IBridge.Status.NEW, false);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.MessageProcessed(hash, message, stats);
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(message);

        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], wordSlot, "written slot");
        assertEq(vm.load(address(eBridge), wordSlot), bytes32(uint256(1) << 44), "bitmap word");
        assertEq(vm.load(address(eBridge), _statusSlot(hash)), bytes32(0), "messageStatus slot");
        _assertRecord(message, IBridge.Status.NEW, true);
        assertEq(Zachary.balance, VALUE);

        // The IDs next to it are untouched.
        assertFalse(_isMarked(taikoChainId, _ID - 1));
        assertFalse(_isMarked(taikoChainId, _ID + 1));
    }

    /// @notice A claim reads both records before it accepts a message, the bit of its ID and the
    /// `messageStatus` entry of its hash, and writes only the former.
    /// @dev The read of `messageStatus` is the legacy status check. It is on for every message ID.
    function test_processMessage_ReadsBothRecordsAndWritesOnlyTheBitmapWord() public {
        uint64[3] memory ids = [uint64(0), _ID, type(uint64).max];
        for (uint256 i; i < ids.length; ++i) {
            IBridge.Message memory message = _taikoMessage(ids[i], Zachary);
            bytes32 statusSlot = _statusSlot(eBridge.hashMessage(message));
            bytes32 wordSlot = _wordSlot(taikoChainId, ids[i]);

            (, bytes32[] memory reads, bytes32[] memory writes) = _processRecordingAccesses(message);

            assertTrue(_contains(reads, wordSlot), "bitmap word not read");
            assertTrue(_contains(reads, statusSlot), "messageStatus not read");
            assertEq(writes.length, 1, "bridge storage writes");
            assertEq(writes[0], wordSlot, "written slot");
        }
    }

    /// @notice IDs in the same bitmap word rewrite one slot, which is created by the first of them
    /// and already non-zero for the others, and the first ID of the next word creates another slot.
    function test_processMessage_IdsInOneWordShareItsSlot() public {
        bytes32 slot = _wordSlot(taikoChainId, _ID);
        bytes32 nextSlot = _wordSlot(taikoChainId, 512);
        assertTrue(slot != nextSlot);

        // 300 creates the word.
        assertEq(_word(taikoChainId, _ID), 0);
        _deliverWritingOnly(_taikoMessage(_ID, Zachary), slot);
        uint256 expected = _bit(_ID);
        assertEq(_word(taikoChainId, _ID), expected);

        // Its neighbour 301, and 256 and 511, the first and the last ID of the word, rewrite it.
        _deliverWritingOnly(_taikoMessage(_ID + 1, Zachary), slot);
        expected |= _bit(_ID + 1);
        assertEq(_word(taikoChainId, _ID), expected);

        _deliverWritingOnly(_taikoMessage(256, Zachary), slot);
        expected |= 1;
        assertEq(_word(taikoChainId, _ID), expected);

        _deliverWritingOnly(_taikoMessage(511, Zachary), slot);
        expected |= uint256(1) << 255;
        assertEq(_word(taikoChainId, _ID), expected);

        // 512 is the first ID of the next word.
        _deliverWritingOnly(_taikoMessage(512, Zachary), nextSlot);
        assertEq(_word(taikoChainId, 512), 1);
        assertEq(_word(taikoChainId, _ID), expected);

        // Exactly the five IDs are processed, none of the IDs around them.
        uint64[6] memory unprocessed = [uint64(255), 257, 299, 302, 510, 513];
        for (uint256 i; i < unprocessed.length; ++i) {
            assertFalse(_isMarked(taikoChainId, unprocessed[i]), "neighbour processed");
        }
        assertEq(Zachary.balance, 5 * VALUE);
    }

    /// @notice The word boundaries lie between the IDs 255 and 256 and between 511 and 512: 255
    /// and 511 are the top bits of the words 0 and 1, 256 and 512 the bottom bits of the words 1
    /// and 2. Processing one side of a boundary leaves the other side unprocessed.
    function test_processMessage_WordBoundariesAt256And512() public {
        bytes32 word0 = _wordSlot(taikoChainId, 0);
        bytes32 word1 = _wordSlot(taikoChainId, 256);
        bytes32 word2 = _wordSlot(taikoChainId, 512);
        assertTrue(word0 != word1 && word1 != word2 && word0 != word2);
        assertEq(_wordSlot(taikoChainId, 255), word0);
        assertEq(_wordSlot(taikoChainId, 511), word1);

        _deliverWritingOnly(_taikoMessage(255, Zachary), word0);
        assertEq(_word(taikoChainId, 255), uint256(1) << 255);
        assertFalse(_isMarked(taikoChainId, 256));
        assertEq(_word(taikoChainId, 256), 0);

        _deliverWritingOnly(_taikoMessage(256, Zachary), word1);
        assertEq(_word(taikoChainId, 256), 1);
        assertEq(_word(taikoChainId, 255), uint256(1) << 255);

        _deliverWritingOnly(_taikoMessage(512, Zachary), word2);
        assertEq(_word(taikoChainId, 512), 1);
        assertFalse(_isMarked(taikoChainId, 511));
        assertEq(_word(taikoChainId, 511), 1);

        _deliverWritingOnly(_taikoMessage(511, Zachary), word1);
        assertEq(_word(taikoChainId, 511), (uint256(1) << 255) | 1);
        assertEq(_word(taikoChainId, 512), 1);

        // The four IDs are processed and the IDs next to them are not.
        uint64[4] memory processed = [uint64(255), 256, 511, 512];
        for (uint256 i; i < processed.length; ++i) {
            assertTrue(_isMarked(taikoChainId, processed[i]));
            _assertNotProcessable(_taikoMessage(processed[i], Zachary));
        }
        uint64[5] memory unprocessed = [uint64(0), 254, 257, 510, 513];
        for (uint256 i; i < unprocessed.length; ++i) {
            assertFalse(_isMarked(taikoChainId, unprocessed[i]), "neighbour processed");
        }
        assertEq(Zachary.balance, 4 * VALUE);
    }

    /// @notice The extreme message IDs are recorded like any other: 0 is the bottom bit of word 0,
    /// `type(uint64).max` the top bit of the last word, 2**56 - 1.
    function test_processMessage_ExtremeIdsAreRecorded() public {
        uint64 maxId = type(uint64).max;
        bytes32 lastWord = keccak256(
            abi.encode((uint256(1) << 56) - 1, keccak256(abi.encode(uint256(taikoChainId), 257)))
        );
        assertEq(_wordSlot(taikoChainId, maxId), lastWord);

        IBridge.Message memory first = _taikoMessage(0, Zachary);
        _deliverWritingOnly(first, _wordSlot(taikoChainId, 0));
        assertEq(_word(taikoChainId, 0), 1);
        _assertRecord(first, IBridge.Status.NEW, true);
        _assertNotProcessable(first);

        IBridge.Message memory last = _taikoMessage(maxId, Zachary);
        _assertRecord(last, IBridge.Status.NEW, false);
        _deliverWritingOnly(last, lastWord);
        assertEq(vm.load(address(eBridge), lastWord), bytes32(uint256(1) << 255));
        _assertRecord(last, IBridge.Status.NEW, true);
        _assertNotProcessable(last);

        // The ID below the last one shares its word and is still unprocessed, and the two ends of
        // the ID range did not touch each other's word.
        assertFalse(_isMarked(taikoChainId, maxId - 1));
        assertFalse(_isMarked(taikoChainId, 1));
        assertEq(_word(taikoChainId, 0), 1);
        _deliverWritingOnly(_taikoMessage(maxId - 255, Zachary), lastWord);
        assertEq(vm.load(address(eBridge), lastWord), bytes32((uint256(1) << 255) | 1));

        assertEq(Zachary.balance, 3 * VALUE);
    }

    /// @notice Message IDs that agree in their low bits and differ in one high bit, up to the top
    /// bit of the 64, lie in different words and are recorded independently: no part of the ID is
    /// dropped on the way to the bitmap.
    function test_processMessage_IdsDifferingOnlyInAHighBitAreIndependent() public {
        uint8[8] memory highBits = [8, 9, 16, 31, 32, 40, 56, 63];
        _deliverWritingOnly(_taikoMessage(_ID, Zachary), _wordSlot(taikoChainId, _ID));

        for (uint256 i; i < highBits.length; ++i) {
            uint64 id = _ID ^ (uint64(1) << highBits[i]);
            bytes32 slot = _wordSlot(taikoChainId, id);
            assertTrue(slot != _wordSlot(taikoChainId, _ID));
            assertFalse(_isMarked(taikoChainId, id), "aliased with another ID");
            assertEq(_word(taikoChainId, id), 0, "bitmap word before");

            _deliverWritingOnly(_taikoMessage(id, Zachary), slot);

            assertTrue(_isMarked(taikoChainId, id));
            assertEq(_word(taikoChainId, id), _bit(_ID), "bitmap word after");
        }

        assertEq(_word(taikoChainId, _ID), _bit(_ID), "word of the first ID");
        assertEq(Zachary.balance, 9 * VALUE);
    }

    /// @notice Two message IDs that differ in a single bit, whichever of the 64 it is, are
    /// recorded independently: processing one leaves the other unprocessed and processable.
    /// @param _id The first message ID.
    /// @param _bitIndex The index of the bit in which the second ID differs.
    function testFuzz_processMessage_IdsDifferingInOneBitAreIndependent(
        uint64 _id,
        uint8 _bitIndex
    )
        public
    {
        uint64 otherId = _id ^ (uint64(1) << (_bitIndex % 64));
        IBridge.Message memory message = _taikoMessage(_id, Zachary);
        IBridge.Message memory other = _taikoMessage(otherId, Zachary);

        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        _assertRecord(message, IBridge.Status.NEW, true);
        _assertRecord(other, IBridge.Status.NEW, false);
        assertEq(_word(taikoChainId, _id), _bit(_id), "bitmap word");

        assertEq(uint8(_process(other, Carol)), uint8(IBridge.Status.DONE));
        _assertRecord(other, IBridge.Status.NEW, true);
        _assertNotProcessable(message);
        _assertNotProcessable(other);
        assertEq(Zachary.balance, 2 * VALUE);
    }

    // ---------------------------------------------------------------
    // Left RETRIABLE
    // ---------------------------------------------------------------

    /// @notice A message whose delivery fails sets its bit and also gets a `messageStatus` entry
    /// for its hash, and cannot be processed again.
    function test_processMessage_RetriableSetsTheBitAndTheMessageStatus() public {
        IBridge.Message memory message = _taikoMessage(_ID, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RETRIABLE);
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(message);

        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(writes.length, 2, "bridge storage writes");
        assertEq(writes[0], _wordSlot(taikoChainId, _ID), "first written slot");
        assertEq(writes[1], _statusSlot(hash), "second written slot");
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        assertEq(
            vm.load(address(eBridge), _statusSlot(hash)),
            bytes32(uint256(IBridge.Status.RETRIABLE)),
            "messageStatus slot"
        );
        _assertRecord(message, IBridge.Status.RETRIABLE, true);
        // The value stays in the bridge.
        assertEq(address(rejectingRecipient).balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);

        _assertNotProcessable(message);
        // Not even once its recipient would accept the Ether: that is what a retry is for.
        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(message);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    /// @notice `retryMessage` delivers a message that was left RETRIABLE, exactly once, and
    /// records it as DONE under its hash. The bitmap is not written again.
    function test_retryMessage_DeliversRetriableMessage() public {
        IBridge.Message memory message = _taikoMessage(_ID, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(message);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.RETRIABLE));
        uint256 bridgeBalance = address(eBridge).balance;

        // Still rejected: the retry fails and changes nothing.
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Carol);
        eBridge.retryMessage(message, false);
        _assertRecord(message, IBridge.Status.RETRIABLE, true);

        rejectingRecipient.setRejecting(false);
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.record();
        vm.prank(Carol);
        eBridge.retryMessage(message, false);
        (, bytes32[] memory writes) = vm.accesses(address(eBridge));

        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _statusSlot(hash), "written slot");
        _assertRecord(message, IBridge.Status.DONE, true);
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        assertEq(address(rejectingRecipient).balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);

        // Delivered: neither a second retry nor another claim pays again.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        eBridge.retryMessage(message, false);
        _assertNotProcessable(message);
        assertEq(address(rejectingRecipient).balance, VALUE);
    }

    /// @notice With recalls enabled, `failMessage` marks a message that was left RETRIABLE as
    /// FAILED and sends its failure signal, after which it can be neither processed nor retried.
    function test_failMessage_FailsRetriableMessage() public {
        assertTrue(eBridge.recallEnabled());
        IBridge.Message memory message = _taikoMessage(_ID, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(message);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.RETRIABLE));
        uint256 bridgeBalance = address(eBridge).balance;
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        assertFalse(eSignalService.isSignalSent(address(eBridge), failureSignal));

        // Only the owner may give up on the message.
        vm.expectRevert(Bridge.B_PERMISSION_DENIED.selector);
        vm.prank(Carol);
        eBridge.failMessage(message);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.FAILED);
        vm.prank(Bob);
        eBridge.failMessage(message);

        _assertRecord(message, IBridge.Status.FAILED, true);
        assertTrue(eSignalService.isSignalSent(address(eBridge), failureSignal));

        // Failed for good, even once the recipient would accept the Ether.
        rejectingRecipient.setRejecting(false);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        eBridge.retryMessage(message, false);
        _assertNotProcessable(message);
        assertEq(address(rejectingRecipient).balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    /// @notice A last-attempt retry that fails marks the message FAILED the same way, and leaves
    /// its ID processed.
    function test_retryMessage_LastAttemptFailsRetriableMessage() public {
        IBridge.Message memory message = _taikoMessage(_ID, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(message);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.RETRIABLE));

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.FAILED);
        vm.prank(Bob);
        eBridge.retryMessage(message, true);

        _assertRecord(message, IBridge.Status.FAILED, true);
        assertTrue(
            eSignalService.isSignalSent(address(eBridge), eBridge.signalForFailedMessage(hash))
        );
        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(message);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    // ---------------------------------------------------------------
    // Replay
    // ---------------------------------------------------------------

    /// @notice A delivered message cannot be processed again, by its owner or by a relayer, with
    /// or without proof bytes, and the bridge pays nothing out.
    function test_processMessage_RevertWhen_IdAlreadyProcessed() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        uint256 word = _word(taikoChainId, _ID);

        _assertNotProcessable(message);

        assertEq(_word(taikoChainId, _ID), word, "bitmap word");
        _assertRecord(message, IBridge.Status.NEW, true);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice A claim that reverts in its payouts leaves no bit behind, so the message can still
    /// be processed once the payout goes through.
    function test_processMessage_RevertedClaimLeavesTheIdUnprocessed() public {
        // The bridge itself is the target, so the value is refunded to the owner, who rejects it.
        IBridge.Message memory message = _taikoMessage(_ID, address(eBridge));
        message.destOwner = address(rejectingRecipient);

        _expectProcessRevert(message, Carol, FAKE_PROOF, LibAddress.ETH_TRANSFER_FAILED.selector);
        assertEq(_word(taikoChainId, _ID), 0, "bitmap word");
        _assertRecord(message, IBridge.Status.NEW, false);

        rejectingRecipient.setRejecting(false);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        assertEq(address(rejectingRecipient).balance, VALUE);
        _assertRecord(message, IBridge.Status.NEW, true);
        _assertNotProcessable(message);
    }

    /// @notice A delivered message has no `messageStatus` entry, which must not make it look
    /// unfinished: it can be neither failed nor retried, no failure signal is sent for it, and no
    /// Ether moves.
    /// @dev A failure signal for a delivered message would let its sender recall on the source
    /// chain what was already paid out here.
    function test_failMessage_RevertWhen_MessageWasDelivered() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        _assertRecord(message, IBridge.Status.NEW, true);

        _assertNotRetriableOrFailable(message);

        _assertRecord(message, IBridge.Status.NEW, true);
        assertEq(Zachary.balance, VALUE);
        assertEq(Bob.balance, 0);
    }

    /// @notice `processMessage` rejects a message that names this chain, or no chain, as its
    /// source, so the bitmap is never written under this chain's own ID.
    function test_processMessage_RevertWhen_SourceChainIsThisChain() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);

        message.srcChainId = ethereumChainId;
        _expectProcessRevert(message, Carol, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        _expectProcessRevert(message, Bob, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        assertFalse(_isMarked(ethereumChainId, _ID));
        assertEq(_word(ethereumChainId, _ID), 0, "bitmap word of this chain");

        message.srcChainId = 0;
        _expectProcessRevert(message, Carol, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        _expectProcessRevert(message, Bob, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        assertFalse(_isMarked(0, _ID));
        assertEq(_word(0, _ID), 0, "bitmap word of chain zero");

        assertEq(Zachary.balance, 0);
    }

    // ---------------------------------------------------------------
    // Source chains
    // ---------------------------------------------------------------

    /// @notice The same message ID from two source chains uses two independent bits in two
    /// different slots.
    function test_processMessage_SameIdFromTwoSourceChainsIsIndependent() public {
        uint64 otherChainId = _registerOtherSourceChain();
        IBridge.Message memory fromTaiko = _taikoMessage(_ID, Zachary);
        IBridge.Message memory fromOther = _taikoMessage(_ID, Zachary);
        fromOther.srcChainId = otherChainId;
        assertTrue(_wordSlot(taikoChainId, _ID) != _wordSlot(otherChainId, _ID));

        _deliverWritingOnly(fromOther, _wordSlot(otherChainId, _ID));
        assertEq(_word(otherChainId, _ID), _bit(_ID));
        assertEq(_word(taikoChainId, _ID), 0);
        _assertRecord(fromOther, IBridge.Status.NEW, true);
        _assertRecord(fromTaiko, IBridge.Status.NEW, false);
        _assertNotProcessable(fromOther);

        _deliverWritingOnly(fromTaiko, _wordSlot(taikoChainId, _ID));
        assertEq(_word(taikoChainId, _ID), _bit(_ID));
        assertEq(_word(otherChainId, _ID), _bit(_ID));
        _assertRecord(fromTaiko, IBridge.Status.NEW, true);
        _assertNotProcessable(fromTaiko);

        assertEq(Zachary.balance, 2 * VALUE);
    }

    // ---------------------------------------------------------------
    // getMessageStatus
    // ---------------------------------------------------------------

    /// @notice `getMessageStatus` is NEW for a message the bridge has never seen, whatever its ID
    /// and its source chain, and processing one message changes the answer for that one ID of
    /// that one source chain only.
    function test_getMessageStatus_IsNewForUnknownMessage() public {
        uint64[4] memory chains = [taikoChainId, taikoChainId + 1, ethereumChainId, 0];
        uint64[5] memory ids = [uint64(0), 1, _ID, 1 << 32, type(uint64).max];
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        for (uint256 c; c < chains.length; ++c) {
            for (uint256 i; i < ids.length; ++i) {
                message.srcChainId = chains[c];
                message.id = ids[i];
                assertEq(uint8(eBridge.getMessageStatus(message)), uint8(IBridge.Status.NEW));
            }
        }

        _process(_taikoMessage(_ID, Zachary), Carol);
        for (uint256 c; c < chains.length; ++c) {
            for (uint256 i; i < ids.length; ++i) {
                message.srcChainId = chains[c];
                message.id = ids[i];
                bool delivered = chains[c] == taikoChainId && ids[i] == _ID;
                assertEq(
                    uint8(eBridge.getMessageStatus(message)),
                    uint8(delivered ? IBridge.Status.DONE : IBridge.Status.NEW)
                );
            }
        }
    }

    /// @notice `getMessageStatus` is DONE for a delivered message, although the message has no
    /// `messageStatus` entry and the raw getter still reads NEW for it.
    function test_getMessageStatus_IsDoneForDeliveredMessage() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        bytes32 hash = eBridge.hashMessage(message);
        assertEq(uint8(eBridge.getMessageStatus(message)), uint8(IBridge.Status.NEW));

        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));

        assertEq(uint8(eBridge.getMessageStatus(message)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.messageStatus(hash)), uint8(IBridge.Status.NEW));
        assertEq(vm.load(address(eBridge), _statusSlot(hash)), bytes32(0), "messageStatus slot");
        assertTrue(_isMarked(taikoChainId, _ID));
    }

    /// @notice `getMessageStatus` returns the `messageStatus` entry whenever there is one. A
    /// message left RETRIABLE reports RETRIABLE although its ID is marked, then DONE once a retry
    /// delivers it or FAILED once it is failed. An entry without a bit, the record of a message
    /// processed before the bitmap existed, is reported as it stands.
    function test_getMessageStatus_ReturnsTheStatusEntryWhenThereIsOne() public {
        IBridge.Message memory retried = _taikoMessage(_ID, address(rejectingRecipient));
        IBridge.Message memory failed = _taikoMessage(_ID + 1, address(rejectingRecipient));
        _process(retried, Carol);
        _process(failed, Carol);

        assertTrue(_isMarked(taikoChainId, _ID));
        assertTrue(_isMarked(taikoChainId, _ID + 1));
        assertEq(uint8(eBridge.getMessageStatus(retried)), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(eBridge.getMessageStatus(failed)), uint8(IBridge.Status.RETRIABLE));

        vm.prank(Bob);
        eBridge.failMessage(failed);
        rejectingRecipient.setRejecting(false);
        vm.prank(Carol);
        eBridge.retryMessage(retried, false);

        assertEq(uint8(eBridge.getMessageStatus(retried)), uint8(IBridge.Status.DONE));
        assertEq(
            uint8(eBridge.messageStatus(eBridge.hashMessage(retried))), uint8(IBridge.Status.DONE)
        );
        assertEq(uint8(eBridge.getMessageStatus(failed)), uint8(IBridge.Status.FAILED));
        assertEq(_word(taikoChainId, _ID), _bit(_ID) | _bit(_ID + 1), "bitmap word");

        // Entries written under the message hash alone, as before the bitmap existed.
        IBridge.Status[3] memory statuses =
            [IBridge.Status.RETRIABLE, IBridge.Status.DONE, IBridge.Status.FAILED];
        for (uint64 i; i < statuses.length; ++i) {
            IBridge.Message memory legacy = _taikoMessage(1000 + i, Zachary);
            _storeLegacyStatus(legacy, statuses[i]);
            assertFalse(_isMarked(taikoChainId, legacy.id));
            assertEq(uint8(eBridge.getMessageStatus(legacy)), uint8(statuses[i]));
        }
    }

    /// @notice On its source chain a message reads NEW once sent and RECALLED once recalled.
    /// Sending does not touch the bitmap: `sendMessage` writes the message counter and nothing
    /// else, and a processed message received under the same ID from the other chain does not
    /// change what a sent message reads.
    /// @dev The bitmap records received messages only. On its source chain a message is tracked in
    /// `messageStatus`, and only once it is recalled.
    function test_getMessageStatus_SentMessageIsNewUntilRecalled() public {
        vm.deal(Carol, 3 * VALUE);
        IBridge.Message memory outgoing = _l1ToL2Message(Carol, VALUE);
        IBridge.Message memory sent;

        for (uint64 id; id < 3; ++id) {
            vm.record();
            vm.prank(Carol);
            (, sent) = eBridge.sendMessage{ value: VALUE }(outgoing);
            (, bytes32[] memory writes) = vm.accesses(address(eBridge));

            assertEq(sent.id, id);
            assertEq(writes.length, 1, "bridge storage writes");
            assertEq(writes[0], bytes32(_NEXT_MESSAGE_ID_SLOT), "written slot");
            assertTrue(eBridge.isMessageSent(sent));
            _assertRecord(sent, IBridge.Status.NEW, false);
            assertFalse(_isMarked(taikoChainId, id));
        }
        assertEq(_word(ethereumChainId, 0), 0, "bitmap word under this chain's ID");
        assertEq(_word(taikoChainId, 0), 0, "bitmap word under Taiko's ID");

        // A message received from Taiko under the last of those IDs is processed as usual, and
        // the message this chain sent under that ID still reads NEW.
        IBridge.Message memory incoming = _taikoMessage(sent.id, Zachary);
        assertEq(uint8(_process(incoming, Carol)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(incoming)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(sent)), uint8(IBridge.Status.NEW));
        assertFalse(_isMarked(ethereumChainId, sent.id));

        vm.prank(Carol);
        eBridge.recallMessage(sent, FAKE_PROOF);
        assertEq(uint8(eBridge.getMessageStatus(sent)), uint8(IBridge.Status.RECALLED));
        _assertRecord(sent, IBridge.Status.RECALLED, false);
        assertEq(uint8(eBridge.getMessageStatus(incoming)), uint8(IBridge.Status.DONE));
    }

    /// @notice A message that carries the source chain and ID of a processed message but names
    /// another destination chain reads NEW, while the same message with this chain as its
    /// destination reads DONE.
    /// @dev A message destined for another chain is never processed here, so the bit of its ID
    /// says nothing about it. On a chain that routes messages to several destinations, the IDs
    /// of the messages it sends and of those it receives from one peer overlap.
    function test_getMessageStatus_IsNewForMessageDestinedForAnotherChain() public {
        IBridge.Message memory delivered = _taikoMessage(_ID, Zachary);
        _process(delivered, Carol);
        assertTrue(_isMarked(taikoChainId, _ID));

        IBridge.Message memory other = _copy(delivered);
        other.to = David;
        uint64[3] memory elsewhere = [taikoChainId + 1, taikoChainId, 0];
        for (uint256 i; i < elsewhere.length; ++i) {
            other.destChainId = elsewhere[i];
            assertEq(uint8(eBridge.getMessageStatus(other)), uint8(IBridge.Status.NEW));
        }

        // Nothing but the destination chain made the difference.
        other.destChainId = ethereumChainId;
        assertEq(uint8(eBridge.getMessageStatus(other)), uint8(IBridge.Status.DONE));
    }

    /// @notice Documented limitation: `getMessageStatus` does not authenticate a message. Any
    /// message that carries the source chain and ID of a processed one and names this chain as its
    /// destination reads DONE, whatever the rest of it says, including when the processed message
    /// is only RETRIABLE.
    /// @dev The DONE answer rests on the bit of the ID alone. What tells the processed message
    /// from one that merely reuses its ID is the `messageStatus` entry, keyed by hash, and that is
    /// what `retryMessage`, `failMessage` and `processMessage` go by.
    function test_getMessageStatus_DoesNotAuthenticateTheMessage() public {
        IBridge.Message memory delivered = _taikoMessage(_ID, Zachary);
        IBridge.Message memory parked = _taikoMessage(_ID + 1, address(rejectingRecipient));
        _process(delivered, Carol);
        _process(parked, Carol);

        // Another message under the delivered ID reads exactly like the delivered one.
        IBridge.Message memory other = _copy(delivered);
        other.to = David;
        other.value = 1000 ether;
        assertTrue(eBridge.hashMessage(other) != eBridge.hashMessage(delivered));
        assertEq(uint8(eBridge.getMessageStatus(delivered)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(other)), uint8(IBridge.Status.DONE));
        _assertNotProcessable(other);

        // Another message under the RETRIABLE ID reads DONE, while the processed one is RETRIABLE.
        other = _copy(parked);
        other.to = David;
        assertEq(uint8(eBridge.getMessageStatus(parked)), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(eBridge.getMessageStatus(other)), uint8(IBridge.Status.DONE));
        _assertNotProcessable(other);
        _assertNotRetriableOrFailable(other);

        // The bit belongs to Taiko's ID: the same ID of another source chain is unaffected.
        other = _copy(delivered);
        other.srcChainId = taikoChainId + 1;
        assertEq(uint8(eBridge.getMessageStatus(other)), uint8(IBridge.Status.NEW));
        assertEq(David.balance, 0);
    }

    // ---------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------

    /// @notice What the bitmap is for: a claim whose ID lands in a word that already holds another
    /// bit rewrites an existing slot, and is cheaper than a claim that creates its word by at least
    /// what separates creating a slot from rewriting one. Where in the word the bit lies makes no
    /// difference.
    /// @dev Every claim runs as a transaction of its own, so each starts with cold storage, and
    /// with a gas limit below the per-transaction cap, so that under EIP-8037 no state-gas
    /// reservoir pays for a new slot out of sight. Creating a slot costs 17,100 gas more than
    /// rewriting one under the current schedule, and 97,920 more under EIP-8037.
    /// forge-config: default.isolate = true
    function test_processMessage_ClaimIntoExistingWordIsCheaperThanCreatingOne() public {
        ClaimGasMeter meter = new ClaimGasMeter();
        // The recipient exists already, so that no claim pays for creating its account.
        vm.deal(Zachary, 1);

        uint256 creating = meter.claim{ gas: 2_000_000 }(eBridge, _taikoMessage(_ID, Zachary));
        uint256 rewriting = meter.claim{ gas: 2_000_000 }(eBridge, _taikoMessage(_ID + 1, Zachary));
        uint256 rewritingTopBit =
            meter.claim{ gas: 2_000_000 }(eBridge, _taikoMessage(511, Zachary));
        uint256 creatingAgain = meter.claim{ gas: 2_000_000 }(eBridge, _taikoMessage(512, Zachary));

        assertGe(creating - rewriting, 17_000, "saving of a claim into an existing word");
        assertApproxEqAbs(rewritingTopBit, rewriting, 100, "claims into an existing word");
        assertApproxEqAbs(creatingAgain, creating, 100, "claims creating a word");
        assertEq(_word(taikoChainId, _ID), (uint256(1) << 255) | _bit(_ID) | _bit(_ID + 1));
        assertEq(_word(taikoChainId, 512), 1);
        assertEq(Zachary.balance, 4 * VALUE + 1);
    }

    // ---------------------------------------------------------------
    // Relayer fee
    // ---------------------------------------------------------------

    /// @notice A relayed, fee-bearing claim reports the same stats as before and pays the relayer
    /// by the same formula, on all of the gas the bridge measured, and refunds the rest of the fee
    /// to the owner.
    function test_processMessage_RelayedClaimFollowsTheFeeFormula() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        message.fee = 0.01 ether;
        bytes32 hash = eBridge.hashMessage(message);

        // Below the 10 gwei per gas the message offers, so the fee is the mean of the message's
        // price and the base fee for the measured gas, and both terms scale with that gas.
        vm.fee(4 gwei);
        uint256 bridgeBalance = address(eBridge).balance;
        uint256 carolBalance = Carol.balance;
        uint256 bobBalance = Bob.balance;

        vm.recordLogs();
        vm.prank(Carol);
        (IBridge.Status status,) = eBridge.processMessage(message, SOME_PROOF);
        Bridge.ProcessingStats memory stats = _processingStats(hash);

        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(stats.numCacheOps, 0);
        assertEq(stats.proofSize, SOME_PROOF.length);
        assertTrue(stats.processedByRelayer);
        assertGt(stats.gasUsedInFeeCalc, eBridge.GAS_OVERHEAD());

        uint256 gasCharged = stats.gasUsedInFeeCalc;
        uint256 maxFee = gasCharged * message.fee / message.gasLimit;
        uint256 baseFee = gasCharged * block.basefee;
        uint256 expectedFee = (maxFee + baseFee) / 2;
        // Guard the branch this test is about: the mean applies and the cap does not.
        assertLt(baseFee, maxFee);
        assertLt(expectedFee, message.fee);

        assertEq(Carol.balance - carolBalance, expectedFee, "relayer fee");
        assertEq(Bob.balance - bobBalance, message.fee - expectedFee, "fee refund");
        assertEq(Zachary.balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE - message.fee);

        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        _assertRecord(message, IBridge.Status.NEW, true);
        _assertNotProcessable(message);
    }

    /// @notice The owner claiming their own fee-bearing message pays no relayer: the whole fee
    /// comes back with the refund, no gas is measured, and the message is recorded the same way.
    function test_processMessage_OwnerClaimRefundsTheWholeFee() public {
        IBridge.Message memory message = _taikoMessage(_ID, Zachary);
        message.fee = 0.01 ether;
        bytes32 hash = eBridge.hashMessage(message);
        uint256 bridgeBalance = address(eBridge).balance;

        vm.recordLogs();
        assertEq(uint8(_process(message, Bob)), uint8(IBridge.Status.DONE));
        Bridge.ProcessingStats memory stats = _processingStats(hash);

        assertFalse(stats.processedByRelayer);
        assertEq(stats.gasUsedInFeeCalc, 0);
        assertEq(Bob.balance, message.fee, "fee refund");
        assertEq(Zachary.balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE - message.fee);
        _assertRecord(message, IBridge.Status.NEW, true);
        _assertNotProcessable(message);
    }

    // ---------------------------------------------------------------
    // Reference model
    // ---------------------------------------------------------------

    /// @notice Drives the bridge through a seed-chosen sequence of claims, retries, owner releases
    /// and owner markings and checks it against a reference model after every step: which calls
    /// are accepted, the exact contents of every bitmap word, both records of every message
    /// presented so far and the status `getMessageStatus` derives from them, and that the
    /// untouched neighbours of an ID stay unprocessed.
    /// @dev The IDs span 200 to 599, so they fall in three bitmap words, and come from two source
    /// chains. Deliveries succeed or fail depending on a recipient that the sequence switches. One
    /// claim in three reuses an ID presented earlier, as the same message or as a different one,
    /// which is what a replay or an attempt to ride on a processed ID looks like. The model is the
    /// rule the bridge is meant to follow: a claim is refused if the message's ID is marked or its
    /// hash has a status entry; a retry needs the hash to be RETRIABLE; a release is refused if
    /// its expiry has passed, and otherwise needs the ID to be marked and the message not to have
    /// been handled before, unmarks the ID and records the hash as DONE and as handled; a marking
    /// through `invalidateMessages` records the hash as DONE and as handled, which closes a later
    /// release to that message, and leaves the bitmap alone.
    /// @param _seed The seed the sequence is derived from.
    function testFuzz_processMessage_MatchesReferenceModel(uint256 _seed) public {
        uint64 otherChainId = _registerOtherSourceChain();
        uint256 bridgeBalance = address(eBridge).balance;
        IBridge.Message[] memory presented = new IBridge.Message[](_FUZZ_STEPS);
        uint256 count;
        // Some time after the first second, so that an expiry can lie in the past.
        vm.warp(1 + uint256(uint32(_seed)));

        for (uint256 i; i < _FUZZ_STEPS; ++i) {
            uint256 rand = uint256(keccak256(abi.encode(_seed, i)));
            uint256 action = rand % 9;

            if (action == 8 && count != 0) {
                _invalidateOnBridgeAndModel(presented[(rand >> 8) % count]);
            } else if (action == 7) {
                rejectingRecipient.setRejecting(!rejectingRecipient.rejecting());
            } else if (action == 6 && count != 0) {
                _releaseOnBridgeAndModel(presented[(rand >> 8) % count], rand >> 128);
            } else if (action == 5 && count != 0) {
                _retryOnBridgeAndModel(presented[(rand >> 8) % count]);
            } else {
                presented[count] = _fuzzMessage(rand, otherChainId, presented, count);
                _claimOnBridgeAndModel(presented[count]);
                _assertNeighbourMatchesModel(presented[count], presented[count].id - 1);
                _assertNeighbourMatchesModel(presented[count], presented[count].id + 1);
                ++count;
            }

            _assertMatchesModel(otherChainId, presented, count);
        }

        // Every accepted delivery paid exactly once, and nothing else left the bridge.
        assertEq(Zachary.balance + address(rejectingRecipient).balance, _modelPaid, "paid out");
        assertEq(address(eBridge).balance, bridgeBalance - _modelPaid, "bridge balance");
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Returns the stats the bridge reported for a message in the logs recorded since
    /// `vm.recordLogs()`.
    /// @param _hash The message hash.
    /// @return stats_ The stats.
    function _processingStats(bytes32 _hash)
        private
        returns (Bridge.ProcessingStats memory stats_)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(eBridge)
                    && logs[i].topics[0] == Bridge.MessageProcessed.selector
                    && logs[i].topics[1] == _hash
            ) {
                (, stats_) = abi.decode(logs[i].data, (IBridge.Message, Bridge.ProcessingStats));
                return stats_;
            }
        }
        revert("MessageProcessed not found");
    }

    /// @dev Derives the message of one claim of the reference-model fuzz test.
    /// @param _rand The random word of the step.
    /// @param _otherChainId The second source chain.
    /// @param _presented The messages of the earlier claims, in its first `_count` elements.
    /// @param _count The number of earlier claims.
    /// @return message_ The message to present.
    function _fuzzMessage(
        uint256 _rand,
        uint64 _otherChainId,
        IBridge.Message[] memory _presented,
        uint256 _count
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_ = _taikoMessage(
            200 + uint64((_rand >> 8) % 400),
            (_rand >> 24) % 3 == 0 ? address(rejectingRecipient) : Zachary
        );
        // Three gas limits, so that two messages with the same ID and recipient can still differ.
        message_.gasLimit += uint32((_rand >> 32) % 3);
        if ((_rand >> 40) % 3 == 0) message_.srcChainId = _otherChainId;
        if (_count != 0 && (_rand >> 48) % 3 == 0) {
            IBridge.Message memory earlier = _presented[(_rand >> 64) % _count];
            message_.id = earlier.id;
            message_.srcChainId = earlier.srcChainId;
        }
    }

    /// @dev Whether a delivery to the message's recipient succeeds right now.
    /// @param _message The message.
    /// @return accepts_ False if the recipient is the rejecting one and it is rejecting.
    function _recipientAccepts(IBridge.Message memory _message)
        private
        view
        returns (bool accepts_)
    {
        accepts_ = _message.to != address(rejectingRecipient) || !rejectingRecipient.rejecting();
    }

    /// @dev Reference model: whether the message's ID is marked as processed.
    /// @param _message The message.
    /// @return marked_ True if the model's bitmap has the ID's bit set.
    function _modelMarked(IBridge.Message memory _message) private view returns (bool marked_) {
        marked_ = _modelWords[_message.srcChainId][_message.id >> 8] & _bit(_message.id) != 0;
    }

    /// @dev Presents a message to `processMessage`, expecting the outcome the reference model
    /// predicts, and records an accepted claim in the model.
    /// @param _message The message.
    function _claimOnBridgeAndModel(IBridge.Message memory _message) private {
        bytes32 hash = eBridge.hashMessage(_message);
        if (_modelMarked(_message) || _modelStatus[hash] != IBridge.Status.NEW) {
            _expectProcessRevert(_message, Carol, FAKE_PROOF, Bridge.B_INVALID_STATUS.selector);
            return;
        }

        bool delivered = _recipientAccepts(_message);
        IBridge.Status status = _process(_message, Carol);
        assertEq(uint8(status), uint8(delivered ? IBridge.Status.DONE : IBridge.Status.RETRIABLE));

        _modelWords[_message.srcChainId][_message.id >> 8] |= _bit(_message.id);
        if (delivered) _modelPaid += VALUE;
        else _modelStatus[hash] = IBridge.Status.RETRIABLE;
    }

    /// @dev Retries a message as a relayer, expecting the outcome the reference model predicts,
    /// and records a successful retry in the model.
    /// @param _message The message.
    function _retryOnBridgeAndModel(IBridge.Message memory _message) private {
        bytes32 hash = eBridge.hashMessage(_message);
        bool retriable = _modelStatus[hash] == IBridge.Status.RETRIABLE;
        bool delivered = retriable && _recipientAccepts(_message);

        if (!retriable) vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        else if (!delivered) vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Carol);
        eBridge.retryMessage(_message, false);

        if (delivered) {
            _modelStatus[hash] = IBridge.Status.DONE;
            _modelPaid += VALUE;
        }
    }

    /// @dev Has the owner pause the bridge, release the ID of a message through
    /// `clearProcessedIds` and unpause it, expecting the outcome the reference model predicts, and
    /// records an accepted release in the model. One release in four carries an expiry that has
    /// just passed, one in four an expiry of the current second, the others one that never passes.
    /// @param _message The message.
    /// @param _rand The random word the expiry is chosen by.
    function _releaseOnBridgeAndModel(
        IBridge.Message memory _message,
        uint256 _rand
    )
        private
    {
        bytes32 hash = eBridge.hashMessage(_message);
        uint64 expiry = NO_EXPIRY;
        if (_rand % 4 == 0) expiry = uint64(block.timestamp) - 1;
        else if (_rand % 4 == 1) expiry = uint64(block.timestamp);

        if (expiry < block.timestamp) {
            _expectClearRevert(_one(_message), expiry, Bridge.B_RELEASE_EXPIRED.selector);
            return;
        }
        if (_modelCleared[hash] || !_modelMarked(_message)) {
            _expectClearRevert(_one(_message), expiry, Bridge.B_INVALID_STATUS.selector);
            return;
        }

        _pause();
        _clearWhilePaused(_one(_message), expiry);
        _unpause();

        _modelCleared[hash] = true;
        _modelWords[_message.srcChainId][_message.id >> 8] &= ~_bit(_message.id);
        _modelStatus[hash] = IBridge.Status.DONE;
    }

    /// @dev Has the owner mark the hash of a message through `invalidateMessages`, which the
    /// bridge accepts whatever the message's records are, and records the marking in the model:
    /// the hash is DONE and handled from then on.
    /// @param _message The message.
    function _invalidateOnBridgeAndModel(IBridge.Message memory _message) private {
        bytes32 hash = eBridge.hashMessage(_message);
        _invalidate(hash);
        _modelStatus[hash] = IBridge.Status.DONE;
        _modelCleared[hash] = true;
    }

    /// @dev Asserts that the three bitmap words in play hold exactly the model's bits for both
    /// source chains, and that every message presented so far has the model's `messageStatus`
    /// entry, the model's bit, and the status that follows from the two.
    /// @param _otherChainId The second source chain.
    /// @param _presented The messages presented so far, in its first `_count` elements.
    /// @param _count The number of messages presented so far.
    function _assertMatchesModel(
        uint64 _otherChainId,
        IBridge.Message[] memory _presented,
        uint256 _count
    )
        private
        view
    {
        uint64[2] memory chains = [taikoChainId, _otherChainId];
        for (uint256 c; c < chains.length; ++c) {
            for (uint64 word; word < 3; ++word) {
                assertEq(_word(chains[c], word << 8), _modelWords[chains[c]][word], "bitmap word");
            }
        }

        for (uint256 i; i < _count; ++i) {
            bytes32 hash = eBridge.hashMessage(_presented[i]);
            assertEq(
                vm.load(address(eBridge), _statusSlot(hash)),
                bytes32(uint256(_modelStatus[hash])),
                "messageStatus slot"
            );
            _assertRecord(_presented[i], _modelStatus[hash], _modelMarked(_presented[i]));
            assertEq(_isCleared(_presented[i]), _modelCleared[hash], "cleared flag");
        }
    }

    /// @dev Asserts that the message just presented, moved to an ID next to its own, reads what
    /// the model says, which is unprocessed unless the sequence processed that ID itself.
    /// @param _message The message just presented.
    /// @param _neighbourId The neighbouring ID.
    function _assertNeighbourMatchesModel(
        IBridge.Message memory _message,
        uint64 _neighbourId
    )
        private
        view
    {
        IBridge.Message memory neighbour = _copy(_message);
        neighbour.id = _neighbourId;
        _assertRecord(
            neighbour, _modelStatus[eBridge.hashMessage(neighbour)], _modelMarked(neighbour)
        );
    }
}
