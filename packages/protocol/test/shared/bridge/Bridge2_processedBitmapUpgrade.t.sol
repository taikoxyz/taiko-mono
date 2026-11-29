// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";

/// @title TestBridge2_processedBitmapUpgrade
/// @notice The bitmap across implementation upgrades: messages recorded in `messageStatus` before
/// a bitmap implementation was installed, the `legacyStatusCheckEndId` that guards them, and what
/// an upgrade keeps.
/// @dev The proxy starts on an implementation with the bitmap off, like every deployed bridge.
/// The scenario: Taiko has assigned the message IDs below 400 when the bitmap implementation, with
/// a cutoff of 300, is installed. The IDs 300 to 399 are therefore at or above the cutoff and may
/// nevertheless have been processed before, with a record in `messageStatus` only.
/// @dev The tests whose name contains `Hazard` pin what a misconfigured or ill-ordered upgrade
/// does. They document behaviour to avoid, not behaviour to rely on.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapUpgrade is TestBridge2BitmapBase {
    uint64 private constant CUTOFF = 300;

    /// @dev Taiko's `nextMessageId` when the bitmap implementation is installed: the lowest value
    /// `legacyStatusCheckEndId` can safely take.
    uint64 private constant TAIKO_NEXT_ID_AT_UPGRADE = 400;

    /// @dev An ID at or above the cutoff that Taiko assigned before the upgrade.
    uint64 private constant LEGACY_ID = 350;

    /// @dev The slot that holds `Bridge.nextMessageId`, see `Bridge_Layout.sol`.
    uint256 private constant NEXT_MESSAGE_ID_SLOT = 251;

    // ---------------------------------------------------------------
    // The legacy check
    // ---------------------------------------------------------------

    /// @notice A message at or above the cutoff that was delivered before the bitmap
    /// implementation was installed cannot be processed again afterwards, although its bit was
    /// never set: below `legacyStatusCheckEndId` the bridge still honours `messageStatus`.
    function test_processMessage_RevertWhen_MessageWasDeliveredBeforeTheUpgrade() public {
        IBridge.Message memory legacy = _taikoMessage(LEGACY_ID, Zachary);
        IBridge.Message memory lastLegacy = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE - 1, Zachary);
        _process(legacy, Carol);
        _process(lastLegacy, Carol);
        _assertStatus(legacy, IBridge.Status.DONE, IBridge.Status.DONE);

        // A first bitmap deployment: the legacy check never ends.
        _upgradeBridge(CUTOFF, NEVER);
        assertEq(_word(taikoChainId, LEGACY_ID), 0, "bitmap word");
        _assertStatus(legacy, IBridge.Status.DONE, IBridge.Status.DONE);
        _assertNotProcessable(legacy);
        _assertNotProcessable(lastLegacy);

        // A later deployment that ends the check exactly where it may end.
        _upgradeBridge(CUTOFF, TAIKO_NEXT_ID_AT_UPGRADE);
        _assertStatus(legacy, IBridge.Status.DONE, IBridge.Status.DONE);
        _assertStatus(lastLegacy, IBridge.Status.DONE, IBridge.Status.DONE);
        _assertNotProcessable(legacy);
        _assertNotProcessable(lastLegacy);

        assertEq(Zachary.balance, 2 * VALUE);
    }

    /// @notice A message at or above the cutoff that was left RETRIABLE before the upgrade keeps
    /// that status, cannot be processed again, and is delivered by a retry afterwards.
    function test_retryMessage_DeliversMessageLeftRetriableBeforeTheUpgrade() public {
        IBridge.Message memory legacy = _taikoMessage(LEGACY_ID, address(rejectingRecipient));
        assertEq(uint8(_process(legacy, Carol)), uint8(IBridge.Status.RETRIABLE));

        _upgradeBridge(CUTOFF, TAIKO_NEXT_ID_AT_UPGRADE);
        _assertStatus(legacy, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);
        _assertNotProcessable(legacy);

        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(legacy);
        vm.prank(Carol);
        eBridge.retryMessage(legacy, false);

        _assertStatus(legacy, IBridge.Status.DONE, IBridge.Status.DONE);
        assertEq(address(rejectingRecipient).balance, VALUE);
        _assertNotProcessable(legacy);
        // Its record stays in `messageStatus`: a retry never touches the bitmap.
        assertEq(_word(taikoChainId, LEGACY_ID), 0, "bitmap word");
    }

    /// @notice A message at or above the cutoff that was left RETRIABLE before the upgrade can
    /// still be failed by its owner afterwards, which sends its failure signal.
    function test_failMessage_FailsMessageLeftRetriableBeforeTheUpgrade() public {
        IBridge.Message memory legacy = _taikoMessage(LEGACY_ID, address(rejectingRecipient));
        bytes32 failureSignal = eBridge.signalForFailedMessage(eBridge.hashMessage(legacy));
        assertEq(uint8(_process(legacy, Carol)), uint8(IBridge.Status.RETRIABLE));

        _upgradeBridge(CUTOFF, TAIKO_NEXT_ID_AT_UPGRADE);
        vm.prank(Bob);
        eBridge.failMessage(legacy);

        _assertStatus(legacy, IBridge.Status.FAILED, IBridge.Status.FAILED);
        assertTrue(eSignalService.isSignalSent(address(eBridge), failureSignal));
        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(legacy);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    /// @notice From `legacyStatusCheckEndId` on, a claim does not read the `messageStatus` slot at
    /// all and the bitmap alone decides. Below it the claim reads both, and below the cutoff it
    /// does not read the bitmap.
    function test_processMessage_ReadsMessageStatusOnlyBelowTheLegacyEnd() public {
        _upgradeBridge(CUTOFF, TAIKO_NEXT_ID_AT_UPGRADE);

        // Below the cutoff: `messageStatus` only.
        IBridge.Message memory message = _taikoMessage(CUTOFF - 1, Zachary);
        bytes32 statusSlot = _statusSlot(eBridge.hashMessage(message));
        bytes32 wordSlot = _wordSlot(taikoChainId, CUTOFF - 1);
        (, bytes32[] memory reads, bytes32[] memory writes) = _processRecordingAccesses(message);
        assertTrue(_contains(reads, statusSlot), "status slot not read below the cutoff");
        assertFalse(_contains(reads, wordSlot), "bitmap read below the cutoff");
        assertEq(writes.length, 1);
        assertEq(writes[0], statusSlot);

        // At or above the cutoff and below the legacy end: the bitmap and `messageStatus`.
        message = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE - 1, Zachary);
        statusSlot = _statusSlot(eBridge.hashMessage(message));
        wordSlot = _wordSlot(taikoChainId, TAIKO_NEXT_ID_AT_UPGRADE - 1);
        (, reads, writes) = _processRecordingAccesses(message);
        assertTrue(_contains(reads, wordSlot), "bitmap not read below the legacy end");
        assertTrue(_contains(reads, statusSlot), "status slot not read below the legacy end");
        assertEq(writes.length, 1);
        assertEq(writes[0], wordSlot);

        // From the legacy end on: the bitmap only.
        message = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE, Zachary);
        statusSlot = _statusSlot(eBridge.hashMessage(message));
        wordSlot = _wordSlot(taikoChainId, TAIKO_NEXT_ID_AT_UPGRADE);
        (, reads, writes) = _processRecordingAccesses(message);
        assertTrue(_contains(reads, wordSlot), "bitmap not read from the legacy end on");
        assertFalse(_contains(reads, statusSlot), "status slot read from the legacy end on");
        assertEq(writes.length, 1);
        assertEq(writes[0], wordSlot);
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(message);
    }

    // ---------------------------------------------------------------
    // Hazards of a misconfigured legacy end
    // ---------------------------------------------------------------

    /// @notice HAZARD, pinned so that it is not mistaken for safe: if `legacyStatusCheckEndId` is
    /// set at or below an ID that was already processed before the bitmap implementation was
    /// installed, that message is delivered a second time.
    /// @dev The value must be at least the source chain's `nextMessageId` at the moment the first
    /// bitmap implementation became active, 400 in this scenario. Here it is 350, the ID of a
    /// message delivered before the upgrade: the bitmap has no bit for it and `messageStatus` is no
    /// longer consulted, so nothing remembers the first delivery.
    function test_processMessage_HazardLegacyEndSetTooLowDeliversLegacyMessageTwice() public {
        IBridge.Message memory legacy = _taikoMessage(LEGACY_ID, Zachary);
        _process(legacy, Carol);
        assertEq(Zachary.balance, VALUE);
        uint256 bridgeBalance = address(eBridge).balance;

        _upgradeBridge(CUTOFF, LEGACY_ID);
        _assertStatus(legacy, IBridge.Status.DONE, IBridge.Status.DONE);

        // The same message is accepted again and paid out again.
        assertEq(uint8(_process(legacy, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");

        // Only now does the bitmap know the ID.
        assertEq(_word(taikoChainId, LEGACY_ID), _bit(LEGACY_ID));
        _assertNotProcessable(legacy);
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: with `legacyStatusCheckEndId`
    /// set too low, a message left RETRIABLE before the upgrade is paid twice, once by a second
    /// `processMessage` and once more by `retryMessage`, and reads RETRIABLE in between although it
    /// was delivered.
    /// @dev While its delivery keeps failing the second `processMessage` reverts, but only because
    /// the status write to RETRIABLE finds the entry already RETRIABLE. That is an accident of the
    /// write, not a check.
    function test_retryMessage_HazardLegacyEndSetTooLowPaysRetriableLegacyMessageTwice() public {
        IBridge.Message memory legacy = _taikoMessage(LEGACY_ID, address(rejectingRecipient));
        assertEq(uint8(_process(legacy, Carol)), uint8(IBridge.Status.RETRIABLE));
        uint256 bridgeBalance = address(eBridge).balance;

        _upgradeBridge(CUTOFF, LEGACY_ID);
        _expectProcessRevert(legacy, Carol, FAKE_PROOF, Bridge.B_INVALID_STATUS.selector);

        // Once the recipient accepts, the message is processed a second time and delivered...
        rejectingRecipient.setRejecting(false);
        assertEq(uint8(_process(legacy, Carol)), uint8(IBridge.Status.DONE));
        assertEq(address(rejectingRecipient).balance, VALUE);
        _assertStatus(legacy, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);

        // ...and the stale RETRIABLE entry lets a retry deliver it again.
        vm.prank(Carol);
        eBridge.retryMessage(legacy, false);
        assertEq(address(rejectingRecipient).balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - 2 * VALUE, "bridge paid twice");
        _assertStatus(legacy, IBridge.Status.DONE, IBridge.Status.DONE);
    }

    /// @notice LIMITATION, as documented on `init3`: marking a message DONE through `init3` does not
    /// stop `processMessage` once its ID is at or above `legacyStatusCheckEndId`, because the claim
    /// no longer reads `messageStatus`. Below the legacy end the invalidation holds.
    function test_init3_HazardDoesNotInvalidateMessageFromTheLegacyEndOn() public {
        _upgradeBridge(CUTOFF, TAIKO_NEXT_ID_AT_UPGRADE);
        IBridge.Message memory guarded = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE - 1, Zachary);
        IBridge.Message memory unguarded = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE, Zachary);

        bytes32[] memory hashes = new bytes32[](2);
        hashes[0] = eBridge.hashMessage(guarded);
        hashes[1] = eBridge.hashMessage(unguarded);
        vm.prank(deployer);
        eBridge.init3(hashes);
        _assertStatus(guarded, IBridge.Status.DONE, IBridge.Status.DONE);
        _assertStatus(unguarded, IBridge.Status.DONE, IBridge.Status.DONE);

        _assertNotProcessable(guarded);

        // The invalidated message at the legacy end is delivered all the same.
        assertEq(uint8(_process(unguarded, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE, "invalidated message was delivered");
    }

    // ---------------------------------------------------------------
    // Hazards of changing the cutoff after the bitmap went live
    // ---------------------------------------------------------------

    /// @notice A later implementation with the same cutoff keeps every message that was delivered
    /// on the bitmap unprocessable, whatever it does to the legacy end.
    function test_processMessage_RevertWhen_UpgradedAgainWithTheSameCutoff() public {
        _upgradeBridge(CUTOFF, NEVER);
        IBridge.Message memory message = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE, Zachary);
        _process(message, Carol);

        _upgradeBridge(CUTOFF, TAIKO_NEXT_ID_AT_UPGRADE);
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(message);

        _upgradeBridge(CUTOFF, CUTOFF);
        _assertNotProcessable(message);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: a later implementation with a
    /// HIGHER cutoff forgets every message that was delivered on the bitmap below that cutoff, and
    /// each of them is delivered again.
    /// @dev A message delivered on the bitmap has no `messageStatus` entry. An implementation that
    /// puts its ID back below the cutoff looks only at `messageStatus`, finds NEW, and accepts the
    /// message, whose signal stays provable forever. `legacyStatusCheckEndId` does not help: it
    /// guards IDs at or above the cutoff.
    function test_processMessage_HazardRaisingTheCutoffDeliversBitmapMessageTwice() public {
        _assertDeliveredTwiceAfterUpgradeTo(TAIKO_NEXT_ID_AT_UPGRADE + 100);
    }

    /// @notice HAZARD, the same as raising the cutoff: rolling the proxy back to an implementation
    /// with the bitmap off, for instance the previous one in an emergency, makes every message that
    /// was delivered on the bitmap deliverable again.
    function test_processMessage_HazardRollingBackToBitmapOffDeliversBitmapMessageTwice() public {
        _assertDeliveredTwiceAfterUpgradeTo(NEVER);
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: a later implementation with a
    /// LOWER cutoff must keep the legacy check on for every ID the earlier implementation processed
    /// below its own cutoff. Ending the check at the new cutoff delivers such a message again.
    /// @dev The first implementation sets its cutoff ahead of the source counter, so the message
    /// with ID 600 is recorded in `messageStatus`. Lowering the cutoff to 500 puts that ID on the
    /// bitmap, which has no bit for it. With the legacy check on, the old record still holds. Once
    /// the check ends at or below 600 it does not: the safe lower bound for
    /// `legacyStatusCheckEndId` is the source chain's counter when the implementation with the
    /// lower cutoff is installed, not when the first bitmap implementation was.
    function test_processMessage_HazardLoweringTheCutoffNeedsTheLegacyCheckForOlderIds() public {
        _upgradeBridge(1000, NEVER);
        IBridge.Message memory message = _taikoMessage(600, Zachary);
        _process(message, Carol);
        _assertStatus(message, IBridge.Status.DONE, IBridge.Status.DONE);
        uint256 bridgeBalance = address(eBridge).balance;

        // Safe: the lower cutoff with the legacy check still on.
        _upgradeBridge(500, NEVER);
        _assertNotProcessable(message);

        // Unsafe: the legacy check ends below an ID that was processed before this upgrade.
        _upgradeBridge(500, 600);
        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");
    }

    // ---------------------------------------------------------------
    // What an upgrade keeps
    // ---------------------------------------------------------------

    /// @notice Installing a bitmap implementation leaves the bridge's existing storage as it was:
    /// the message counter, every `messageStatus` entry, the owner, and an empty bitmap.
    function test_upgradeTo_KeepsNextMessageIdAndMessageStatusEntries() public {
        // Three messages sent from this chain, one of them recalled.
        vm.deal(Carol, 3 * VALUE);
        IBridge.Message memory outgoing = _l1ToL2Message(Carol, VALUE);
        IBridge.Message memory recalled;
        for (uint256 i; i < 3; ++i) {
            vm.prank(Carol);
            (, recalled) = eBridge.sendMessage{ value: VALUE }(outgoing);
        }
        vm.prank(Carol);
        eBridge.recallMessage(recalled, FAKE_PROOF);

        // Three messages received from Taiko: delivered, left retriable, and failed.
        IBridge.Message memory delivered = _taikoMessage(LEGACY_ID, Zachary);
        IBridge.Message memory parked = _taikoMessage(LEGACY_ID + 1, address(rejectingRecipient));
        IBridge.Message memory failed = _taikoMessage(LEGACY_ID + 2, address(rejectingRecipient));
        _process(delivered, Carol);
        _process(parked, Carol);
        _process(failed, Carol);
        vm.prank(Bob);
        eBridge.failMessage(failed);

        bytes32 counterSlot = vm.load(address(eBridge), bytes32(NEXT_MESSAGE_ID_SLOT));
        address owner = eBridge.owner();
        assertEq(eBridge.nextMessageId(), 3);

        _upgradeBridge(CUTOFF, NEVER);

        assertEq(eBridge.nextMessageId(), 3);
        assertEq(vm.load(address(eBridge), bytes32(NEXT_MESSAGE_ID_SLOT)), counterSlot);
        assertEq(eBridge.owner(), owner);
        _assertStatus(recalled, IBridge.Status.RECALLED, IBridge.Status.RECALLED);
        _assertStatus(delivered, IBridge.Status.DONE, IBridge.Status.DONE);
        _assertStatus(parked, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);
        _assertStatus(failed, IBridge.Status.FAILED, IBridge.Status.FAILED);

        // The bitmap starts out empty: its slot was an unused gap slot before.
        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0));
        assertEq(_word(taikoChainId, LEGACY_ID), 0, "bitmap word");

        // The counter carries on where it was.
        vm.deal(Carol, VALUE);
        vm.prank(Carol);
        (, IBridge.Message memory next) = eBridge.sendMessage{ value: VALUE }(outgoing);
        assertEq(next.id, 3);
        assertEq(eBridge.nextMessageId(), 4);
    }

    /// @notice `init2` leaves the message counter alone, although it clears a reserved field in
    /// the same storage slot. The bitmap on the other chain relies on this bridge never assigning
    /// an ID twice.
    function test_init2_KeepsNextMessageId() public {
        vm.deal(Carol, 3 * VALUE);
        IBridge.Message memory outgoing = _l1ToL2Message(Carol, VALUE);
        for (uint256 i; i < 2; ++i) {
            vm.prank(Carol);
            eBridge.sendMessage{ value: VALUE }(outgoing);
        }
        assertEq(eBridge.nextMessageId(), 2);
        bytes32 counterSlot = vm.load(address(eBridge), bytes32(NEXT_MESSAGE_ID_SLOT));

        vm.prank(deployer);
        eBridge.init2();

        assertEq(eBridge.nextMessageId(), 2);
        assertEq(vm.load(address(eBridge), bytes32(NEXT_MESSAGE_ID_SLOT)), counterSlot);
        vm.prank(Carol);
        (, IBridge.Message memory next) = eBridge.sendMessage{ value: VALUE }(outgoing);
        assertEq(next.id, 2);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Delivers a message on the bitmap, upgrades to an implementation with another cutoff
    /// that lies above the message's ID, and asserts that the message is then delivered again.
    /// @param _laterCutoff The cutoff of the later implementation.
    function _assertDeliveredTwiceAfterUpgradeTo(uint64 _laterCutoff) private {
        _upgradeBridge(CUTOFF, NEVER);
        IBridge.Message memory message = _taikoMessage(TAIKO_NEXT_ID_AT_UPGRADE, Zachary);
        _process(message, Carol);
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotProcessable(message);
        assertEq(Zachary.balance, VALUE);
        uint256 bridgeBalance = address(eBridge).balance;

        _upgradeBridge(_laterCutoff, NEVER);

        // The bit is still there, but nothing reads it any more.
        assertEq(_word(taikoChainId, TAIKO_NEXT_ID_AT_UPGRADE), _bit(TAIKO_NEXT_ID_AT_UPGRADE));
        _assertStatus(message, IBridge.Status.NEW, IBridge.Status.NEW);

        assertEq(uint8(_process(message, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");
    }
}
