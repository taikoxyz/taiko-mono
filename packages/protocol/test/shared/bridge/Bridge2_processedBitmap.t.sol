// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { LibAddress } from "src/shared/libs/LibAddress.sol";

/// @title TestBridge2_processedBitmap
/// @notice How `processMessage` records a received message once its ID is at or above
/// `cutoffMessageId`: one bit in a bitmap word shared by 256 IDs, plus a `messageStatus` entry only
/// when the message is left RETRIABLE.
/// @dev The bridge runs with a cutoff of 300 and a legacy check that never ends, the configuration
/// of a first bitmap deployment. 300 is not a multiple of 256, so the IDs 256 to 299 lie in the
/// first bitmap word that is used while they are still recorded in `messageStatus`.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmap is TestBridge2BitmapBase {
    uint64 private constant CUTOFF = 300;

    /// @dev The number of steps of the reference-model fuzz test.
    uint256 private constant FUZZ_STEPS = 24;

    /// @dev Reference model: the bitmap words a correct bridge holds, by source chain and word.
    mapping(uint64 srcChainId => mapping(uint256 wordIndex => uint256 bits)) private modelWords;

    /// @dev Reference model: the status of every message the fuzz test has had processed.
    mapping(bytes32 msgHash => IBridge.Status status) private modelStatus;

    /// @notice Deploys the fixture and installs the bitmap implementation.
    function setUp() public override {
        super.setUp();
        _upgradeBridge(CUTOFF, NEVER);
    }

    // ---------------------------------------------------------------
    // Below the cutoff
    // ---------------------------------------------------------------

    /// @notice Below the cutoff a claim is recorded as before: in the `messageStatus` entry of its
    /// hash and nowhere else, whether it is delivered or left retriable.
    function test_processMessage_BelowCutoffWritesOnlyTheMessageStatusSlot() public {
        IBridge.Message memory delivered = _taikoMessage(CUTOFF - 1, Zachary);
        bytes32 hash = eBridge.hashMessage(delivered);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(delivered);

        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _statusSlot(hash), "written slot");
        _assertStatus(delivered, IBridge.Status.DONE, IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(delivered);

        IBridge.Message memory parked = _taikoMessage(CUTOFF - 2, address(rejectingRecipient));
        hash = eBridge.hashMessage(parked);
        (status,, writes) = _processRecordingAccesses(parked);

        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _statusSlot(hash), "written slot");
        _assertStatus(parked, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);
        _assertNotProcessable(parked);

        // Both IDs lie in the word the cutoff ID uses, and neither left a bit in it.
        assertEq(_wordSlot(taikoChainId, CUTOFF - 1), _wordSlot(taikoChainId, CUTOFF));
        assertEq(_word(taikoChainId, CUTOFF), 0, "bitmap word");
    }

    // ---------------------------------------------------------------
    // At or above the cutoff, delivered on the first try
    // ---------------------------------------------------------------

    /// @notice A message at the cutoff that is delivered by its first `processMessage` call sets
    /// its bit and writes nothing else: no `messageStatus` entry is created, and both events are
    /// emitted as before.
    function test_processMessage_AtCutoffWritesOnlyTheBitmapWord() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, Zachary);
        bytes32 hash = eBridge.hashMessage(message);
        // The message carries no fee, so no gas is measured.
        Bridge.ProcessingStats memory stats;
        stats.processedByRelayer = true;

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.MessageProcessed(hash, message, stats);
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(message);

        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _wordSlot(taikoChainId, CUTOFF), "written slot");
        assertEq(_word(taikoChainId, CUTOFF), _bit(CUTOFF), "bitmap word");
        assertEq(vm.load(address(eBridge), _statusSlot(hash)), bytes32(0), "messageStatus slot");
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice IDs in the same bitmap word rewrite one slot, which is created by the first of them
    /// and already non-zero for the others, and the first ID of the next word creates another slot.
    function test_processMessage_IdsInOneWordShareItsSlot() public {
        bytes32 slot = _wordSlot(taikoChainId, CUTOFF);
        bytes32 nextSlot = _wordSlot(taikoChainId, 512);
        assertTrue(slot != nextSlot);

        // 300 creates the word.
        assertEq(_word(taikoChainId, CUTOFF), 0);
        _assertWritesOnly(_taikoMessage(CUTOFF, Zachary), slot);
        uint256 expected = _bit(CUTOFF);
        assertEq(_word(taikoChainId, CUTOFF), expected);

        // 301 and 511, the last ID of the word, rewrite it.
        _assertWritesOnly(_taikoMessage(CUTOFF + 1, Zachary), slot);
        expected |= _bit(CUTOFF + 1);
        assertEq(_word(taikoChainId, CUTOFF), expected);

        _assertWritesOnly(_taikoMessage(511, Zachary), slot);
        expected |= _bit(511);
        assertEq(_word(taikoChainId, CUTOFF), expected);
        assertEq(_bit(511), uint256(1) << 255);

        // 512 is the first ID of the next word.
        _assertWritesOnly(_taikoMessage(512, Zachary), nextSlot);
        assertEq(_word(taikoChainId, 512), 1);
        assertEq(_word(taikoChainId, CUTOFF), expected);

        // 256 lies in the first word but below the cutoff: it stays on `messageStatus`.
        IBridge.Message memory below = _taikoMessage(256, Zachary);
        assertEq(_wordSlot(taikoChainId, 256), slot);
        _assertWritesOnly(below, _statusSlot(eBridge.hashMessage(below)));
        assertEq(_word(taikoChainId, CUTOFF), expected);

        assertEq(Zachary.balance, 5 * VALUE);
    }

    /// @notice The word boundary lies between the IDs 255 and 256: 255 is the top bit of word 0,
    /// 256 the bottom bit of word 1, and 0 shares word 0 with 255.
    function test_processMessage_WordBoundaryBetween255And256() public {
        _upgradeBridge(0, NEVER);
        bytes32 word0 = _wordSlot(taikoChainId, 0);
        bytes32 word1 = _wordSlot(taikoChainId, 256);
        assertTrue(word0 != word1);
        assertEq(_wordSlot(taikoChainId, 255), word0);

        _assertWritesOnly(_taikoMessage(255, Zachary), word0);
        assertEq(_word(taikoChainId, 255), uint256(1) << 255);

        _assertWritesOnly(_taikoMessage(256, Zachary), word1);
        assertEq(_word(taikoChainId, 256), 1);
        assertEq(_word(taikoChainId, 255), uint256(1) << 255);

        _assertWritesOnly(_taikoMessage(0, Zachary), word0);
        assertEq(_word(taikoChainId, 0), (uint256(1) << 255) | 1);

        // Their neighbours are untouched.
        _assertStatus(_taikoMessage(1, Zachary), IBridge.Status.NEW, IBridge.Status.NEW);
        _assertStatus(_taikoMessage(254, Zachary), IBridge.Status.NEW, IBridge.Status.NEW);
        _assertStatus(_taikoMessage(257, Zachary), IBridge.Status.NEW, IBridge.Status.NEW);
    }

    /// @notice A cutoff of zero puts every received message on the bitmap, the first ID included.
    function test_processMessage_CutoffZeroPutsEveryMessageOnTheBitmap() public {
        _upgradeBridge(0, 0);
        IBridge.Message memory message = _taikoMessage(0, Zachary);

        _assertWritesOnly(message, _wordSlot(taikoChainId, 0));
        assertEq(_word(taikoChainId, 0), 1);
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(message);
    }

    /// @notice `type(uint64).max` is the value that switches the bitmap off, yet the one message ID
    /// equal to it is still recorded on the bitmap, because the cutoff is inclusive.
    /// @dev Pinned as a corner of the comparison, not as something a deployment can meet: a source
    /// bridge assigns IDs from a counter and cannot reach this one.
    function test_processMessage_MaxIdIsOnTheBitmapEvenWhenTheCutoffIsMax() public {
        _upgradeBridge(NEVER, NEVER);
        IBridge.Message memory message = _taikoMessage(NEVER, Zachary);

        _assertWritesOnly(message, _wordSlot(taikoChainId, NEVER));
        assertEq(_word(taikoChainId, NEVER), uint256(1) << 255);
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(message);

        // One ID lower the bitmap is out of play, as it is for every real message.
        IBridge.Message memory below = _taikoMessage(NEVER - 1, Zachary);
        _assertWritesOnly(below, _statusSlot(eBridge.hashMessage(below)));
        _assertStatus(below, IBridge.Status.DONE, IBridge.Status.DONE);
    }

    // ---------------------------------------------------------------
    // Replay
    // ---------------------------------------------------------------

    /// @notice A message recorded on the bitmap cannot be processed again, by its owner or by a
    /// relayer, with or without proof bytes, and the bridge pays nothing out.
    function test_processMessage_RevertWhen_IdAlreadyProcessed() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF + 7, Zachary);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        uint256 word = _word(taikoChainId, CUTOFF + 7);

        _assertNotProcessable(message);

        assertEq(_word(taikoChainId, CUTOFF + 7), word, "bitmap word");
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice A claim that reverts in its payouts leaves no bit behind, so the message can still
    /// be processed once the payout goes through.
    function test_processMessage_RevertedClaimLeavesTheIdUnprocessed() public {
        // The bridge itself is the target, so the value is refunded to the owner, who rejects it.
        IBridge.Message memory message = _taikoMessage(CUTOFF, address(eBridge));
        message.destOwner = address(rejectingRecipient);

        _expectProcessRevert(message, Carol, FAKE_PROOF, LibAddress.ETH_TRANSFER_FAILED.selector);
        assertEq(_word(taikoChainId, CUTOFF), 0, "bitmap word");
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.NEW);

        rejectingRecipient.setRejecting(false);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        assertEq(address(rejectingRecipient).balance, VALUE);
        _assertNotProcessable(message);
    }

    /// @notice A message delivered on the bitmap has no `messageStatus` entry, which must not make
    /// it look unfinished: it can be neither failed nor retried, no failure signal is sent for
    /// it, and no Ether moves.
    /// @dev A failure signal for a delivered message would let its sender recall on the source
    /// chain what was already paid out here.
    function test_failMessage_RevertWhen_MessageWasDeliveredOnTheBitmap() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, Zachary);
        bytes32 failureSignal = eBridge.signalForFailedMessage(eBridge.hashMessage(message));
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        eBridge.failMessage(message);

        address[2] memory callers = [Bob, Carol];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            eBridge.retryMessage(message, false);

            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            eBridge.retryMessage(message, true);
        }

        assertFalse(eSignalService.isSignalSent(address(eBridge), failureSignal));
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        assertEq(address(eBridge).balance, bridgeBalance, "bridge balance");
        assertEq(Zachary.balance, VALUE);
        assertEq(Bob.balance, 0);
    }

    /// @notice `processMessage` rejects a message that names this chain, or no chain, as its
    /// source, so the bitmap is never written under this chain's own ID.
    function test_processMessage_RevertWhen_SourceChainIsThisChain() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, Zachary);

        message.srcChainId = ethereumChainId;
        _expectProcessRevert(message, Carol, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        _expectProcessRevert(message, Bob, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        assertEq(_word(ethereumChainId, CUTOFF), 0, "bitmap word of this chain");

        message.srcChainId = 0;
        _expectProcessRevert(message, Carol, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        _expectProcessRevert(message, Bob, FAKE_PROOF, Bridge.B_INVALID_CHAINID.selector);
        assertEq(_word(0, CUTOFF), 0, "bitmap word of chain zero");

        assertEq(Zachary.balance, 0);
    }

    // ---------------------------------------------------------------
    // Left RETRIABLE at or above the cutoff
    // ---------------------------------------------------------------

    /// @notice A message at or above the cutoff whose delivery fails sets its bit and also gets a
    /// `messageStatus` entry for its hash, and cannot be processed again.
    function test_processMessage_RetriableSetsTheBitAndTheMessageStatus() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(message);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RETRIABLE);
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(message);

        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(writes.length, 2, "bridge storage writes");
        assertEq(writes[0], _wordSlot(taikoChainId, CUTOFF), "first written slot");
        assertEq(writes[1], _statusSlot(hash), "second written slot");
        assertEq(_word(taikoChainId, CUTOFF), _bit(CUTOFF), "bitmap word");
        _assertStatus(message, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);
        assertEq(address(rejectingRecipient).balance, 0);

        _assertNotProcessable(message);
    }

    /// @notice `retryMessage` delivers a message that was left RETRIABLE at or above the cutoff,
    /// exactly once.
    function test_retryMessage_DeliversRetriableMessageAboveCutoff() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(message);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.RETRIABLE));
        uint256 bridgeBalance = address(eBridge).balance;

        // Still rejected: the retry fails and changes nothing.
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Carol);
        eBridge.retryMessage(message, false);
        _assertStatus(message, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);

        rejectingRecipient.setRejecting(false);
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.prank(Carol);
        eBridge.retryMessage(message, false);

        _assertStatus(message, IBridge.Status.DONE, IBridge.Status.DONE);
        assertEq(address(rejectingRecipient).balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);

        // Delivered: neither a second retry nor another claim pays again.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        eBridge.retryMessage(message, false);
        _assertNotProcessable(message);
        assertEq(address(rejectingRecipient).balance, VALUE);
    }

    /// @notice `failMessage` marks a message that was left RETRIABLE at or above the cutoff as
    /// FAILED and sends its failure signal, after which it can be neither processed nor retried.
    function test_failMessage_FailsRetriableMessageAboveCutoff() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, address(rejectingRecipient));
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

        _assertStatus(message, IBridge.Status.FAILED, IBridge.Status.FAILED);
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

    // ---------------------------------------------------------------
    // Source chains
    // ---------------------------------------------------------------

    /// @notice The same message ID from two source chains uses two independent bits in two
    /// different slots.
    function test_processMessage_SameIdFromTwoSourceChainsIsIndependent() public {
        uint64 otherChainId = _registerOtherSourceChain();
        IBridge.Message memory fromTaiko = _taikoMessage(CUTOFF, Zachary);
        IBridge.Message memory fromOther = _taikoMessage(CUTOFF, Zachary);
        fromOther.srcChainId = otherChainId;
        assertTrue(_wordSlot(taikoChainId, CUTOFF) != _wordSlot(otherChainId, CUTOFF));

        _assertWritesOnly(fromOther, _wordSlot(otherChainId, CUTOFF));
        assertEq(_word(otherChainId, CUTOFF), _bit(CUTOFF));
        assertEq(_word(taikoChainId, CUTOFF), 0);
        _assertStatus(fromOther, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertStatus(fromTaiko, IBridge.Status.NEW, IBridge.Status.NEW);
        _assertNotProcessable(fromOther);

        _assertWritesOnly(fromTaiko, _wordSlot(taikoChainId, CUTOFF));
        assertEq(_word(taikoChainId, CUTOFF), _bit(CUTOFF));
        _assertStatus(fromTaiko, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(fromTaiko);

        assertEq(Zachary.balance, 2 * VALUE);
    }

    // ---------------------------------------------------------------
    // getMessageStatus
    // ---------------------------------------------------------------

    /// @notice `getMessageStatus` is NEW for a message the bridge has never seen, on either side of
    /// the cutoff.
    function test_getMessageStatus_IsNewForMessageNeverSeen() public view {
        _assertStatus(_taikoMessage(CUTOFF - 1, Zachary), IBridge.Status.NEW, IBridge.Status.NEW);
        _assertStatus(_taikoMessage(CUTOFF, Zachary), IBridge.Status.NEW, IBridge.Status.NEW);
        _assertStatus(_taikoMessage(NEVER, Zachary), IBridge.Status.NEW, IBridge.Status.NEW);
    }

    /// @notice Documented limitation: at or above the cutoff `getMessageStatus` answers DONE for
    /// any message that carries the source chain and ID of a processed one, whatever the rest of
    /// it says, including when the real message with that ID is only RETRIABLE.
    /// @dev The answer does not authenticate the message. Below the cutoff the status is keyed by
    /// hash, so a message that merely reuses an ID reads NEW.
    function test_getMessageStatus_IsDoneForAnyMessageReusingAProcessedId() public {
        IBridge.Message memory delivered = _taikoMessage(CUTOFF, Zachary);
        IBridge.Message memory parked = _taikoMessage(CUTOFF + 1, address(rejectingRecipient));
        IBridge.Message memory legacy = _taikoMessage(CUTOFF - 1, Zachary);
        _process(delivered, Carol);
        _process(parked, Carol);
        _process(legacy, Carol);

        IBridge.Message memory other = _copy(delivered);
        other.to = David;
        other.value = 1000 ether;
        _assertStatus(other, IBridge.Status.NEW, IBridge.Status.DONE);

        other = _copy(parked);
        other.to = David;
        _assertStatus(parked, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);
        _assertStatus(other, IBridge.Status.NEW, IBridge.Status.DONE);

        other = _copy(legacy);
        other.to = David;
        _assertStatus(other, IBridge.Status.NEW, IBridge.Status.NEW);

        // The bit belongs to Taiko's ID: a message of this chain with the same ID is unaffected.
        other = _copy(delivered);
        other.srcChainId = ethereumChainId;
        other.destChainId = taikoChainId;
        _assertStatus(other, IBridge.Status.NEW, IBridge.Status.NEW);
    }

    /// @notice A message that reuses the source chain and ID of a processed message but names
    /// another destination chain reads NEW, while the same message with this chain as its
    /// destination reads DONE.
    /// @dev A message destined for another chain is never processed here, so the bit of its ID
    /// says nothing about it.
    function test_getMessageStatus_IsNewForMessageReusingAProcessedIdForAnotherChain() public {
        IBridge.Message memory delivered = _taikoMessage(CUTOFF, Zachary);
        _process(delivered, Carol);

        // Destined for this chain, the reused ID reads DONE.
        IBridge.Message memory other = _copy(delivered);
        other.to = David;
        _assertStatus(other, IBridge.Status.NEW, IBridge.Status.DONE);

        // Destined for a third chain, for its own source chain or for no chain, it reads NEW.
        uint64[3] memory elsewhere = [taikoChainId + 1, taikoChainId, 0];
        for (uint256 i; i < elsewhere.length; ++i) {
            other.destChainId = elsewhere[i];
            _assertStatus(other, IBridge.Status.NEW, IBridge.Status.NEW);
        }

        // Nothing but the destination chain made the difference.
        other.destChainId = ethereumChainId;
        _assertStatus(other, IBridge.Status.NEW, IBridge.Status.DONE);
    }

    /// @notice `getMessageStatus` never answers from the bitmap for a message of this chain: on its
    /// source chain a message's status is its `messageStatus` entry.
    /// @dev `processMessage` cannot set a bit under this chain's own ID, so the test plants one
    /// in storage. It pins the guard in `getMessageStatus`, which no reachable state exercises.
    function test_getMessageStatus_IgnoresTheBitmapForMessageOfThisChain() public {
        vm.store(address(eBridge), _wordSlot(ethereumChainId, CUTOFF), bytes32(type(uint256).max));
        IBridge.Message memory outgoing = _taikoMessage(CUTOFF, Zachary);
        outgoing.srcChainId = ethereumChainId;
        outgoing.destChainId = taikoChainId;

        _assertStatus(outgoing, IBridge.Status.NEW, IBridge.Status.NEW);
    }

    // ---------------------------------------------------------------
    // Relayer fee
    // ---------------------------------------------------------------

    /// @notice A relayed, fee-bearing claim at or above the cutoff reports the same stats as
    /// before and pays the relayer by the same formula, on all of the gas the bridge measured.
    function test_processMessage_RelayedClaimAboveCutoffFollowsTheFeeFormula() public {
        IBridge.Message memory message = _taikoMessage(CUTOFF, Zachary);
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

        assertEq(_word(taikoChainId, CUTOFF), _bit(CUTOFF), "bitmap word");
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(message);
    }

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @notice The constructor rejects a legacy check that would end below the cutoff.
    function test_constructor_RevertWhen_LegacyEndBelowCutoff() public {
        vm.expectRevert(Bridge.B_INVALID_VALUE.selector);
        new Bridge(address(resolver), address(eSignalService), address(0), address(0), true, 10, 9);

        vm.expectRevert(Bridge.B_INVALID_VALUE.selector);
        new Bridge(
            address(resolver), address(eSignalService), address(0), address(0), true, NEVER, 0
        );
    }

    /// @notice The constructor accepts a legacy check that ends at the cutoff or later and exposes
    /// both values.
    function test_constructor_AcceptsLegacyEndAtOrAboveCutoff() public {
        uint64[2][4] memory params =
            [[uint64(10), 10], [uint64(0), 0], [uint64(0), NEVER], [NEVER, NEVER]];
        for (uint256 i; i < params.length; ++i) {
            Bridge impl = new Bridge(
                address(resolver),
                address(eSignalService),
                address(0),
                address(0),
                true,
                params[i][0],
                params[i][1]
            );
            assertEq(impl.cutoffMessageId(), params[i][0]);
            assertEq(impl.legacyStatusCheckEndId(), params[i][1]);
        }
    }

    // ---------------------------------------------------------------
    // Reference model
    // ---------------------------------------------------------------

    /// @notice Presents a seed-chosen sequence of messages to `processMessage` and checks the
    /// bridge against a reference model after every step: which claims are accepted, the exact
    /// contents of every bitmap word, the status of every message presented so far, and that the
    /// untouched neighbours of an ID stay unprocessed.
    /// @dev The IDs span 200 to 599, so they fall on both sides of the cutoff and in three bitmap
    /// words, and come from two source chains. Deliveries succeed or fail at random. One step in
    /// three reuses an ID presented earlier, as the same message or as a different one, which is
    /// what a replay or an attempt to ride on a processed ID looks like. The model is the rule the
    /// bridge is meant to follow: below the cutoff a message is refused if its hash was processed,
    /// at or above it if its ID was.
    /// @param _seed The seed the sequence is derived from.
    function testFuzz_processMessage_MatchesReferenceModel(uint256 _seed) public {
        uint64 otherChainId = _registerOtherSourceChain();
        uint256 bridgeBalance = address(eBridge).balance;
        IBridge.Message[] memory presented = new IBridge.Message[](FUZZ_STEPS);
        bytes32[] memory hashes = new bytes32[](FUZZ_STEPS);
        uint256 delivered;

        for (uint256 i; i < FUZZ_STEPS; ++i) {
            presented[i] = _fuzzMessage(_seed, i, otherChainId, presented);
            hashes[i] = eBridge.hashMessage(presented[i]);

            if (_presentToBridgeAndModel(presented[i], hashes[i])) ++delivered;

            _assertMatchesModel(otherChainId, presented, hashes, i + 1);
            _assertNeighbourMatchesModel(presented[i], presented[i].id - 1);
            _assertNeighbourMatchesModel(presented[i], presented[i].id + 1);
        }

        // Every accepted delivery paid exactly once, and nothing else left the bridge.
        assertEq(Zachary.balance, delivered * VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - delivered * VALUE);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Processes a message and asserts that the bridge wrote exactly one storage slot.
    /// @param _message The message.
    /// @param _slot The slot the bridge is expected to write.
    function _assertWritesOnly(IBridge.Message memory _message, bytes32 _slot) private {
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(_message);
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _slot, "written slot");
    }

    /// @dev Registers a bridge for a second source chain, so that this bridge accepts its messages.
    /// @return otherChainId_ The ID of that chain.
    function _registerOtherSourceChain() private returns (uint64 otherChainId_) {
        otherChainId_ = taikoChainId + 1;
        address otherBridge = randAddress();
        vm.prank(deployer);
        resolver.registerAddress(otherChainId_, "bridge", otherBridge);
    }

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

    /// @dev Derives the message of one step of the reference-model fuzz test.
    /// @param _seed The seed of the sequence.
    /// @param _step The index of the step.
    /// @param _otherChainId The second source chain.
    /// @param _presented The messages of the earlier steps, in its first `_step` elements.
    /// @return message_ The message to present.
    function _fuzzMessage(
        uint256 _seed,
        uint256 _step,
        uint64 _otherChainId,
        IBridge.Message[] memory _presented
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        uint256 rand = uint256(keccak256(abi.encode(_seed, _step)));
        bool failing = (rand >> 16) % 4 == 0;

        message_ = _taikoMessage(
            200 + uint64(rand % 400), failing ? address(rejectingRecipient) : Zachary
        );
        if ((rand >> 32) % 3 == 0) message_.srcChainId = _otherChainId;
        if (_step != 0 && (rand >> 48) % 3 == 0) {
            IBridge.Message memory earlier = _presented[(rand >> 64) % _step];
            message_.id = earlier.id;
            message_.srcChainId = earlier.srcChainId;
        }
    }

    /// @dev Presents a message to the bridge, expecting the outcome the reference model predicts,
    /// and records an accepted claim in the model.
    /// @param _message The message.
    /// @param _hash The hash of the message.
    /// @return delivered_ True if the claim was accepted and delivered the message's value.
    function _presentToBridgeAndModel(
        IBridge.Message memory _message,
        bytes32 _hash
    )
        private
        returns (bool delivered_)
    {
        if (_modelRefuses(_message, _hash)) {
            _expectProcessRevert(_message, Carol, FAKE_PROOF, Bridge.B_INVALID_STATUS.selector);
            return false;
        }

        delivered_ = _message.to != address(rejectingRecipient);
        IBridge.Status status = _process(_message, Carol);
        assertEq(uint8(status), uint8(delivered_ ? IBridge.Status.DONE : IBridge.Status.RETRIABLE));

        modelStatus[_hash] = status;
        if (_message.id >= CUTOFF) {
            modelWords[_message.srcChainId][_message.id >> 8] |= _bit(_message.id);
        }
    }

    /// @dev Reference model: whether a correct bridge refuses to process the message.
    /// @param _message The message.
    /// @param _hash The hash of the message.
    /// @return refuses_ True if the message's hash was processed, or, at or above the cutoff, its
    /// ID.
    function _modelRefuses(
        IBridge.Message memory _message,
        bytes32 _hash
    )
        private
        view
        returns (bool refuses_)
    {
        if (modelStatus[_hash] != IBridge.Status.NEW) return true;
        if (_message.id < CUTOFF) return false;
        refuses_ = modelWords[_message.srcChainId][_message.id >> 8] & _bit(_message.id) != 0;
    }

    /// @dev Reference model: the status a correct bridge reports for the message.
    /// @param _message The message.
    /// @param _hash The hash of the message.
    /// @return status_ The status its hash was processed to, or DONE if only its ID was, or NEW.
    function _modelReports(
        IBridge.Message memory _message,
        bytes32 _hash
    )
        private
        view
        returns (IBridge.Status status_)
    {
        status_ = modelStatus[_hash];
        if (status_ == IBridge.Status.NEW && _modelRefuses(_message, _hash)) {
            status_ = IBridge.Status.DONE;
        }
    }

    /// @dev Asserts that the three bitmap words in play hold exactly the model's bits for both
    /// source chains, and that every message presented so far has the model's `messageStatus`
    /// entry and reports the model's status.
    /// @param _otherChainId The second source chain.
    /// @param _presented The messages presented so far, in its first `_count` elements.
    /// @param _hashes The hashes of those messages.
    /// @param _count The number of messages presented so far.
    function _assertMatchesModel(
        uint64 _otherChainId,
        IBridge.Message[] memory _presented,
        bytes32[] memory _hashes,
        uint256 _count
    )
        private
        view
    {
        uint64[2] memory chains = [taikoChainId, _otherChainId];
        for (uint256 c; c < chains.length; ++c) {
            for (uint64 word; word < 3; ++word) {
                assertEq(_word(chains[c], word << 8), modelWords[chains[c]][word], "bitmap word");
            }
        }

        for (uint256 i; i < _count; ++i) {
            assertEq(
                uint8(eBridge.getMessageStatus(_presented[i])),
                uint8(_modelReports(_presented[i], _hashes[i])),
                "getMessageStatus"
            );
            // At or above the cutoff only a message left RETRIABLE has a `messageStatus` entry.
            IBridge.Status raw = modelStatus[_hashes[i]];
            if (_presented[i].id >= CUTOFF && raw == IBridge.Status.DONE) raw = IBridge.Status.NEW;
            assertEq(
                vm.load(address(eBridge), _statusSlot(_hashes[i])),
                bytes32(uint256(raw)),
                "messageStatus"
            );
        }
    }

    /// @dev Asserts that an ID next to the one just presented reports what the model says, which
    /// is NEW unless the sequence processed that ID itself.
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
        assertEq(
            uint8(eBridge.getMessageStatus(neighbour)),
            uint8(_modelReports(neighbour, eBridge.hashMessage(neighbour))),
            "neighbour status"
        );
    }
}
