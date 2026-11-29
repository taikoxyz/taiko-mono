// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";

/// @title TestBridge2_processedBitmapUpgrade
/// @notice The bitmap on a bridge that existed before it: messages recorded in `messageStatus`
/// only, the legacy status check that keeps honouring those records, and what an upgrade to this
/// implementation keeps.
/// @dev The implementation deployed before the bitmap recorded every received message as one
/// `messageStatus` entry, in the mapping at slot 252, and wrote nothing at slot 257, which was
/// part of its storage gap. That implementation is not part of this repository any more, so the
/// tests write its records straight into the proxy's storage, at the slots it used, instead of
/// producing them through it. What is under test is this implementation reading them.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapUpgrade is TestBridge2BitmapBase {
    /// @dev The ID of a message that was processed before the bitmap existed.
    uint64 private constant _LEGACY_ID = 350;

    /// @dev Taiko's `nextMessageId` at the upgrade in the scenario: every ID below it may have a
    /// legacy record, every ID from it on is recorded on the bitmap.
    uint64 private constant _TAIKO_NEXT_ID_AT_UPGRADE = 400;

    /// @dev The slot that holds `Bridge.nextMessageId`, see `Bridge_Layout.sol`.
    uint256 private constant _NEXT_MESSAGE_ID_SLOT = 251;

    /// @dev The ERC-1967 implementation slot of the bridge proxy.
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The messages a bridge had handled before the upgrade.
    struct LegacyMessages {
        // Received from Taiko and delivered.
        IBridge.Message delivered;
        // Received from Taiko and left RETRIABLE.
        IBridge.Message parked;
        // Received from Taiko, left RETRIABLE and then failed.
        IBridge.Message failed;
        // Sent to Taiko and recalled.
        IBridge.Message recalled;
    }

    // ---------------------------------------------------------------
    // The legacy status check
    // ---------------------------------------------------------------

    /// @notice A message that was delivered before the bitmap existed cannot be processed again,
    /// although its bit was never set: `processMessage` still requires its `messageStatus` entry
    /// to be empty. The same holds for every other status a legacy entry can have.
    function test_processMessage_RevertWhen_MessageHasLegacyStatus() public {
        IBridge.Status[4] memory statuses = [
            IBridge.Status.DONE,
            IBridge.Status.RETRIABLE,
            IBridge.Status.FAILED,
            IBridge.Status.RECALLED
        ];
        uint256 bridgeBalance = address(eBridge).balance;

        for (uint64 i; i < statuses.length; ++i) {
            IBridge.Message memory legacy = _taikoMessage(_LEGACY_ID + i, Zachary);
            _storeLegacyStatus(legacy, statuses[i]);
            _assertRecord(legacy, statuses[i], false);

            _assertNotProcessable(legacy);

            // The refused claims did not mark the ID either.
            _assertRecord(legacy, statuses[i], false);
        }

        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word");
        assertEq(Zachary.balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    /// @notice A legacy entry is keyed by message hash, as every record was before the bitmap. It
    /// blocks its own message and says nothing about the ID: another message under that ID is
    /// processed, as it was before the upgrade, and from then on the ID is taken.
    function test_processMessage_LegacyEntryBlocksOnlyItsOwnHash() public {
        IBridge.Message memory legacy = _taikoMessage(_LEGACY_ID, Zachary);
        _storeLegacyStatus(legacy, IBridge.Status.DONE);
        IBridge.Message memory other = _copy(legacy);
        other.to = David;
        _assertRecord(other, IBridge.Status.NEW, false);

        assertEq(uint8(_process(other, Carol)), uint8(IBridge.Status.DONE));

        assertEq(David.balance, VALUE);
        _assertRecord(other, IBridge.Status.NEW, true);
        _assertRecord(legacy, IBridge.Status.DONE, true);
        _assertNotProcessable(other);
        _assertNotProcessable(legacy);
        assertEq(Zachary.balance, 0);
    }

    /// @notice A message that was left RETRIABLE before the bitmap existed keeps that status,
    /// cannot be processed again, and is delivered by a retry, which records it under its hash and
    /// leaves the bitmap alone.
    function test_retryMessage_DeliversLegacyRetriableMessage() public {
        IBridge.Message memory legacy = _taikoMessage(_LEGACY_ID, address(rejectingRecipient));
        _storeLegacyStatus(legacy, IBridge.Status.RETRIABLE);
        uint256 bridgeBalance = address(eBridge).balance;

        // Processing is refused whether or not the delivery would succeed.
        _assertNotProcessable(legacy);
        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(legacy);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(eBridge.hashMessage(legacy), IBridge.Status.DONE);
        vm.prank(Carol);
        eBridge.retryMessage(legacy, false);

        _assertRecord(legacy, IBridge.Status.DONE, false);
        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word");
        assertEq(address(rejectingRecipient).balance, VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - VALUE);

        // Delivered once: neither another claim nor another retry pays again.
        _assertNotProcessable(legacy);
        _assertNotRetriableOrFailable(legacy);
        assertEq(address(rejectingRecipient).balance, VALUE);
    }

    /// @notice A message that was left RETRIABLE before the bitmap existed can still be failed by
    /// its owner, which sends its failure signal, and is then neither processable nor retriable.
    function test_failMessage_FailsLegacyRetriableMessage() public {
        IBridge.Message memory legacy = _taikoMessage(_LEGACY_ID, address(rejectingRecipient));
        bytes32 failureSignal = eBridge.signalForFailedMessage(eBridge.hashMessage(legacy));
        _storeLegacyStatus(legacy, IBridge.Status.RETRIABLE);

        vm.prank(Bob);
        eBridge.failMessage(legacy);

        _assertRecord(legacy, IBridge.Status.FAILED, false);
        assertTrue(eSignalService.isSignalSent(address(eBridge), failureSignal));
        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(legacy);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        eBridge.retryMessage(legacy, false);
        assertEq(address(rejectingRecipient).balance, 0);
    }

    // ---------------------------------------------------------------
    // init3
    // ---------------------------------------------------------------

    /// @notice A message whose hash `init3` marked cannot be processed: `init3` writes DONE into
    /// the `messageStatus` entry, which the legacy status check reads, and leaves the bitmap alone.
    function test_processMessage_RevertWhen_HashWasMarkedByInit3() public {
        IBridge.Message memory marked = _taikoMessage(_LEGACY_ID, Zachary);
        IBridge.Message memory unmarked = _taikoMessage(_LEGACY_ID + 1, Zachary);
        bytes32 hash = eBridge.hashMessage(marked);

        bytes32[] memory hashes = new bytes32[](1);
        hashes[0] = hash;
        vm.prank(deployer);
        eBridge.init3(hashes);

        assertEq(
            vm.load(address(eBridge), _statusSlot(hash)),
            bytes32(uint256(IBridge.Status.DONE)),
            "messageStatus slot"
        );
        _assertRecord(marked, IBridge.Status.DONE, false);
        _assertNotProcessable(marked);
        _assertNotRetriableOrFailable(marked);
        assertEq(Zachary.balance, 0);

        // The message next to it is processed as usual.
        assertEq(uint8(_process(unmarked, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        assertEq(_word(taikoChainId, _LEGACY_ID), _bit(_LEGACY_ID + 1), "bitmap word");
    }

    /// @notice As documented on `init3`: marking the hash of a message that was processed on the
    /// bitmap does not release its message ID. Another message under that ID stays blocked until
    /// the owner releases the ID through `clearProcessedIds`.
    function test_init3_DoesNotReleaseTheMessageId() public {
        IBridge.Message memory forged = _taikoMessage(_TAIKO_NEXT_ID_AT_UPGRADE, David);
        IBridge.Message memory genuine = _taikoMessage(_TAIKO_NEXT_ID_AT_UPGRADE, Zachary);
        assertEq(uint8(_process(forged, Carol)), uint8(IBridge.Status.DONE));

        bytes32[] memory hashes = new bytes32[](1);
        hashes[0] = eBridge.hashMessage(forged);
        vm.prank(deployer);
        eBridge.init3(hashes);

        _assertRecord(forged, IBridge.Status.DONE, true);
        _assertRecord(genuine, IBridge.Status.NEW, true);
        _assertNotProcessable(genuine);
        assertEq(Zachary.balance, 0);

        _clear(forged);
        assertEq(uint8(_process(genuine, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, VALUE);
        _assertNotProcessable(forged);
        assertEq(David.balance, VALUE);
    }

    // ---------------------------------------------------------------
    // Upgrade
    // ---------------------------------------------------------------

    /// @notice Upgrading a proxy that holds legacy records to this implementation leaves its
    /// storage as it was: the message counter, the owner, every `messageStatus` entry, and an
    /// empty bitmap, whose slot is untouched. `getMessageStatus` reports every legacy message by
    /// its `messageStatus` entry.
    function test_upgradeTo_KeepsLegacyRecordsAndLeavesTheBitmapEmpty() public {
        LegacyMessages memory legacy = _plantLegacyRecords();
        bytes32 counterSlot = vm.load(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT));
        address owner = eBridge.owner();
        assertEq(eBridge.nextMessageId(), 3);

        _upgradeToNewImpl();

        assertEq(eBridge.nextMessageId(), 3);
        assertEq(vm.load(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT)), counterSlot);
        assertEq(eBridge.owner(), owner);
        _assertRecord(legacy.delivered, IBridge.Status.DONE, false);
        _assertRecord(legacy.parked, IBridge.Status.RETRIABLE, false);
        _assertRecord(legacy.failed, IBridge.Status.FAILED, false);
        _assertRecord(legacy.recalled, IBridge.Status.RECALLED, false);

        // The bitmap starts out empty: its slot was an unused gap slot before.
        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");
        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word");

        // The counter carries on where it was.
        vm.deal(Carol, VALUE);
        vm.prank(Carol);
        (, IBridge.Message memory next) =
            eBridge.sendMessage{ value: VALUE }(_l1ToL2Message(Carol, VALUE));
        assertEq(next.id, 3);
        assertEq(eBridge.nextMessageId(), 4);
    }

    /// @notice After the upgrade the messages handled before it stay unprocessable, a legacy
    /// RETRIABLE message is still delivered by a retry, and messages claimed from then on are
    /// recorded on the bitmap, which is first written by the first of them.
    /// @dev The scenario: Taiko has assigned the message IDs below 400 when the upgrade happens.
    /// The IDs 350 to 352 were processed before it; 399 was sent before it and is claimed after
    /// it; 400 is the first message sent after it.
    function test_upgradeTo_OldMessagesStayUnprocessableAndNewOnesUseTheBitmap() public {
        LegacyMessages memory legacy = _plantLegacyRecords();
        uint256 bridgeBalance = address(eBridge).balance;
        _upgradeToNewImpl();

        // Nothing handled before the upgrade is processed again, and trying leaves the bitmap
        // unwritten.
        _assertNotProcessable(legacy.delivered);
        _assertNotProcessable(legacy.parked);
        _assertNotProcessable(legacy.failed);
        rejectingRecipient.setRejecting(false);
        _assertNotProcessable(legacy.parked);
        _assertNotProcessable(legacy.failed);
        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word before first use");
        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");

        // The parked message is delivered by a retry, the failed one stays failed.
        vm.prank(Carol);
        eBridge.retryMessage(legacy.parked, false);
        _assertRecord(legacy.parked, IBridge.Status.DONE, false);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Bob);
        eBridge.retryMessage(legacy.failed, false);
        assertEq(address(rejectingRecipient).balance, VALUE);

        // A message sent before the upgrade and claimed after it, and the first message sent
        // after it, both go on the bitmap, in the word the legacy IDs lie in.
        IBridge.Message memory unclaimed = _taikoMessage(_TAIKO_NEXT_ID_AT_UPGRADE - 1, Zachary);
        IBridge.Message memory fresh = _taikoMessage(_TAIKO_NEXT_ID_AT_UPGRADE, Zachary);
        bytes32 wordSlot = _wordSlot(taikoChainId, _LEGACY_ID);
        assertEq(_wordSlot(taikoChainId, _TAIKO_NEXT_ID_AT_UPGRADE), wordSlot);

        _deliverWritingOnly(unclaimed, wordSlot);
        _deliverWritingOnly(fresh, wordSlot);

        assertEq(
            _word(taikoChainId, _LEGACY_ID),
            _bit(_TAIKO_NEXT_ID_AT_UPGRADE - 1) | _bit(_TAIKO_NEXT_ID_AT_UPGRADE),
            "bitmap word"
        );
        _assertRecord(unclaimed, IBridge.Status.NEW, true);
        _assertRecord(fresh, IBridge.Status.NEW, true);
        _assertNotProcessable(unclaimed);
        _assertNotProcessable(fresh);

        // The legacy messages are still told apart by their status entries alone, and the
        // mapping's own slot is never written.
        _assertRecord(legacy.delivered, IBridge.Status.DONE, false);
        _assertRecord(legacy.failed, IBridge.Status.FAILED, false);
        _assertNotProcessable(legacy.delivered);
        _assertNotProcessable(legacy.parked);
        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");

        assertEq(Zachary.balance, 2 * VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - 3 * VALUE);
    }

    /// @notice A later implementation that reads the bitmap keeps every message that was recorded
    /// on it unprocessable: the bits live in the proxy's storage and survive the upgrade.
    function test_upgradeTo_KeepsProcessedIds() public {
        IBridge.Message memory delivered = _taikoMessage(_TAIKO_NEXT_ID_AT_UPGRADE, Zachary);
        IBridge.Message memory parked =
            _taikoMessage(_TAIKO_NEXT_ID_AT_UPGRADE + 1, address(rejectingRecipient));
        _process(delivered, Carol);
        _process(parked, Carol);
        uint256 word = _word(taikoChainId, _TAIKO_NEXT_ID_AT_UPGRADE);
        assertEq(word, _bit(_TAIKO_NEXT_ID_AT_UPGRADE) | _bit(_TAIKO_NEXT_ID_AT_UPGRADE + 1));

        _upgradeToNewImpl();

        assertEq(_word(taikoChainId, _TAIKO_NEXT_ID_AT_UPGRADE), word, "bitmap word");
        _assertRecord(delivered, IBridge.Status.NEW, true);
        _assertRecord(parked, IBridge.Status.RETRIABLE, true);
        _assertNotProcessable(delivered);
        _assertNotProcessable(parked);
        _assertNotRetriableOrFailable(delivered);
        assertEq(Zachary.balance, VALUE);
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
        bytes32 counterSlot = vm.load(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT));

        vm.prank(deployer);
        eBridge.init2();

        assertEq(eBridge.nextMessageId(), 2);
        assertEq(vm.load(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT)), counterSlot);
        vm.prank(Carol);
        (, IBridge.Message memory next) = eBridge.sendMessage{ value: VALUE }(outgoing);
        assertEq(next.id, 2);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Gives the bridge the records of an earlier life: three messages sent to Taiko, the
    /// last of them recalled, and three messages received from Taiko with the legacy status
    /// entries of a delivered, a parked and a failed message. None of them has a bit.
    /// @return legacy_ The recalled message and the three received ones.
    function _plantLegacyRecords() private returns (LegacyMessages memory legacy_) {
        vm.deal(Carol, 3 * VALUE);
        IBridge.Message memory outgoing = _l1ToL2Message(Carol, VALUE);
        for (uint256 i; i < 3; ++i) {
            vm.prank(Carol);
            (, legacy_.recalled) = eBridge.sendMessage{ value: VALUE }(outgoing);
        }
        vm.prank(Carol);
        eBridge.recallMessage(legacy_.recalled, FAKE_PROOF);

        legacy_.delivered = _taikoMessage(_LEGACY_ID, Zachary);
        legacy_.parked = _taikoMessage(_LEGACY_ID + 1, address(rejectingRecipient));
        legacy_.failed = _taikoMessage(_LEGACY_ID + 2, address(rejectingRecipient));
        _storeLegacyStatus(legacy_.delivered, IBridge.Status.DONE);
        _storeLegacyStatus(legacy_.parked, IBridge.Status.RETRIABLE);
        _storeLegacyStatus(legacy_.failed, IBridge.Status.FAILED);

        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");
        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word");
    }

    /// @dev Upgrades the bridge proxy to a newly deployed implementation, keeping its storage.
    /// @return impl_ The new implementation.
    function _upgradeToNewImpl() private returns (address impl_) {
        address previous =
            address(uint160(uint256(vm.load(address(eBridge), _IMPLEMENTATION_SLOT))));
        impl_ = _newBridgeImpl();
        assertTrue(impl_ != previous);

        vm.prank(deployer);
        eBridge.upgradeTo(impl_);

        assertEq(
            address(uint160(uint256(vm.load(address(eBridge), _IMPLEMENTATION_SLOT)))),
            impl_,
            "implementation"
        );
    }
}
