// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { Bridge_PreBitmap } from "test/shared/bridge/helpers/Bridge_PreBitmap.sol";

/// @title TestBridge2_processedBitmapLegacy
/// @notice The upgrade of an existing bridge to the bitmap implementation, run against the code
/// that was deployed before it: the proxy starts on `Bridge_PreBitmap`, a frozen copy of the last
/// implementation without the bitmap, handles real messages there, and is then upgraded.
/// @dev The pre-bitmap implementation records every received message as one `messageStatus`
/// entry and has no upgrade floor, so the upgrade away from it needs nothing but the owner. The
/// way back is refused, see `Bridge2_upgradeFloor.t.sol`.
/// @dev As in the other bitmap tests the signal service accepts every proof, so that only the
/// bridge's own records decide what is processed.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapLegacy is TestBridge2BitmapBase {
    /// @dev The ID of the first message the bridge receives before the upgrade.
    uint64 private constant _LEGACY_ID = 350;

    /// @dev Taiko's `nextMessageId` at the upgrade in the scenario: every ID below it may have a
    /// legacy record, every ID from it on is recorded on the bitmap.
    uint64 private constant _TAIKO_NEXT_ID_AT_UPGRADE = 400;

    /// @dev The slot that holds `Bridge.nextMessageId`, see `Bridge_Layout.sol`.
    uint256 private constant _NEXT_MESSAGE_ID_SLOT = 251;

    /// @dev The ERC-1967 implementation slot of the bridge proxy.
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The messages the bridge handled before the upgrade.
    struct LegacyMessages {
        // Received from Taiko and delivered.
        IBridge.Message delivered;
        // Received from Taiko and left RETRIABLE.
        IBridge.Message parked;
        // Received from Taiko, left RETRIABLE and then failed by its owner.
        IBridge.Message failed;
        // Sent to Taiko and recalled.
        IBridge.Message recalled;
    }

    /// @dev Deploys the Ethereum bridge behind a proxy that runs the pre-bitmap implementation,
    /// with the settings the base fixture gives the bitmap implementation.
    function setUpOnEthereum() internal override {
        eSignalService = deploySignalServiceWithoutProof(
            address(this), address(uint160(uint256(keccak256("REMOTE_SIGNAL_SERVICE_E")))), deployer
        );
        eBridge = deployBridge(
            address(
                new Bridge_PreBitmap(
                    address(resolver),
                    address(eSignalService),
                    getQuotaManager(),
                    getPauser(),
                    getRecallEnabled()
                )
            )
        );
        vm.deal(address(eBridge), 10_000 ether);
    }

    // ---------------------------------------------------------------
    // Upgrade
    // ---------------------------------------------------------------

    /// @notice Upgrading a proxy from the pre-bitmap implementation leaves its storage as it was:
    /// the message counter, the owner, every `messageStatus` entry, and an empty bitmap whose
    /// slots were never written. `getMessageStatus` reports every legacy message by its entry.
    function test_upgradeTo_KeepsLegacyRecordsAndLeavesTheBitmapEmpty() public {
        LegacyMessages memory legacy = _handleMessagesBeforeTheUpgrade();
        bytes32 counterSlot = vm.load(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT));
        address owner = eBridge.owner();
        uint256 bridgeBalance = address(eBridge).balance;
        assertEq(eBridge.nextMessageId(), 3);

        _upgradeToBitmap();

        assertEq(eBridge.nextMessageId(), 3);
        assertEq(vm.load(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT)), counterSlot);
        assertEq(eBridge.owner(), owner);
        assertFalse(eBridge.paused());
        assertEq(address(eBridge).balance, bridgeBalance);
        _assertRecord(legacy.delivered, IBridge.Status.DONE, false);
        _assertRecord(legacy.parked, IBridge.Status.RETRIABLE, false);
        _assertRecord(legacy.failed, IBridge.Status.FAILED, false);
        _assertRecord(legacy.recalled, IBridge.Status.RECALLED, false);
        assertEq(uint8(eBridge.getMessageStatus(legacy.delivered)), uint8(IBridge.Status.DONE));
        assertEq(uint8(eBridge.getMessageStatus(legacy.parked)), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(eBridge.getMessageStatus(legacy.failed)), uint8(IBridge.Status.FAILED));
        assertEq(uint8(eBridge.getMessageStatus(legacy.recalled)), uint8(IBridge.Status.RECALLED));

        // The bitmap and the record of released messages start out empty: their slots were unused
        // gap slots before.
        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");
        assertEq(vm.load(address(eBridge), bytes32(CLEARED_MESSAGES_SLOT)), bytes32(0), "slot 258");
        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word");
        assertFalse(_isCleared(legacy.delivered));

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
        LegacyMessages memory legacy = _handleMessagesBeforeTheUpgrade();
        uint256 bridgeBalance = address(eBridge).balance;
        _upgradeToBitmap();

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
        _assertRecord(unclaimed, IBridge.Status.NEW, false);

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

        // One delivery before the upgrade, one retry and two deliveries after it.
        assertEq(Zachary.balance, 3 * VALUE);
        assertEq(address(eBridge).balance, bridgeBalance - 3 * VALUE);
    }

    // ---------------------------------------------------------------
    // clearProcessedIds
    // ---------------------------------------------------------------

    /// @notice A forged message can take the ID of a message that was delivered before the
    /// upgrade, because that delivery left no bit. Releasing the ID again afterwards opens nothing:
    /// the forged message is held back by the status entry the release gives it, and the legacy
    /// message by the entry it has had since its delivery.
    function test_clearProcessedIds_ForgedMessageOnLegacyIdIsReleasedAndBothStayUnprocessable()
        public
    {
        LegacyMessages memory legacy = _handleMessagesBeforeTheUpgrade();
        _upgradeToBitmap();
        assertEq(Zachary.balance, VALUE);

        // The same source chain and ID as the delivered legacy message, the rest forged.
        IBridge.Message memory forged = _copy(legacy.delivered);
        forged.to = David;
        forged.value = 5 ether;
        assertEq(uint8(_process(forged, Carol)), uint8(IBridge.Status.DONE));
        assertEq(David.balance, 5 ether);
        _assertRecord(forged, IBridge.Status.NEW, true);
        _assertRecord(legacy.delivered, IBridge.Status.DONE, true);
        _assertNotProcessable(legacy.delivered);
        uint256 bridgeBalance = address(eBridge).balance;

        _clear(forged);

        _assertRecord(forged, IBridge.Status.DONE, false);
        _assertRecord(legacy.delivered, IBridge.Status.DONE, false);
        assertTrue(_isCleared(forged));
        assertFalse(_isCleared(legacy.delivered));
        _assertNotProcessable(forged);
        _assertNotProcessable(legacy.delivered);
        _assertNotRetriableOrFailable(forged);
        _assertNotRetriableOrFailable(legacy.delivered);

        // Neither message can be passed to a release now: the forged one was handled, and the
        // legacy one never had a bit.
        _expectClearRevert(forged, Bridge.B_INVALID_STATUS.selector);
        _expectClearRevert(legacy.delivered, Bridge.B_INVALID_STATUS.selector);
        _assertNotProcessable(forged);
        _assertNotProcessable(legacy.delivered);

        assertEq(Zachary.balance, VALUE);
        assertEq(David.balance, 5 ether);
        assertEq(address(eBridge).balance, bridgeBalance);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Has the pre-bitmap implementation handle real messages: three sent to Taiko, the last
    /// of them recalled, and three received from Taiko, one delivered, one left RETRIABLE and one
    /// left RETRIABLE and then failed. Each leaves a `messageStatus` entry and nothing else.
    /// @return legacy_ The recalled message and the three received ones.
    function _handleMessagesBeforeTheUpgrade() private returns (LegacyMessages memory legacy_) {
        // The proxy really runs the implementation without the bitmap: it has neither the status
        // view nor the version the upgrade floor asks for.
        vm.expectRevert();
        eBridge.getMessageStatus(_taikoMessage(_LEGACY_ID, Zachary));
        vm.expectRevert();
        eBridge.PROCESSED_IDS_VERSION();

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

        // A delivery writes the status entry of the message hash and no other slot.
        _deliverWritingOnly(legacy_.delivered, _statusSlot(eBridge.hashMessage(legacy_.delivered)));
        assertEq(uint8(_process(legacy_.parked, Carol)), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(_process(legacy_.failed, Carol)), uint8(IBridge.Status.RETRIABLE));
        vm.prank(Bob);
        eBridge.failMessage(legacy_.failed);

        _assertLegacyStatus(legacy_.delivered, IBridge.Status.DONE);
        _assertLegacyStatus(legacy_.parked, IBridge.Status.RETRIABLE);
        _assertLegacyStatus(legacy_.failed, IBridge.Status.FAILED);
        _assertLegacyStatus(legacy_.recalled, IBridge.Status.RECALLED);
        assertEq(Zachary.balance, VALUE);
        assertEq(vm.load(address(eBridge), bytes32(PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");
        assertEq(vm.load(address(eBridge), bytes32(CLEARED_MESSAGES_SLOT)), bytes32(0), "slot 258");
        assertEq(_word(taikoChainId, _LEGACY_ID), 0, "bitmap word");
    }

    /// @dev Asserts the `messageStatus` entry of a message on the pre-bitmap implementation, which
    /// has no other record and no `getMessageStatus`.
    /// @param _message The message.
    /// @param _status The expected entry.
    function _assertLegacyStatus(
        IBridge.Message memory _message,
        IBridge.Status _status
    )
        private
        view
    {
        bytes32 hash = eBridge.hashMessage(_message);
        assertEq(uint8(eBridge.messageStatus(hash)), uint8(_status), "legacy messageStatus");
        assertEq(
            vm.load(address(eBridge), _statusSlot(hash)),
            bytes32(uint256(_status)),
            "legacy messageStatus slot"
        );
    }

    /// @dev Upgrades the proxy from the pre-bitmap implementation to the bitmap implementation,
    /// as its owner, which is all the pre-bitmap implementation asks for.
    function _upgradeToBitmap() private {
        address impl = _newBridgeImpl();
        vm.prank(deployer);
        eBridge.upgradeTo(impl);

        assertEq(
            address(uint160(uint256(vm.load(address(eBridge), _IMPLEMENTATION_SLOT)))),
            impl,
            "implementation"
        );
        assertEq(eBridge.PROCESSED_IDS_VERSION(), 1);
    }
}
