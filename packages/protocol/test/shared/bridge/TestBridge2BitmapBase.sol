// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2Base } from "./TestBridge2Base.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import {
    MessageReceiver_RejectingUntilSwitched
} from "test/shared/bridge/helpers/MessageReceiver_RejectingUntilSwitched.sol";

/// @title TestBridge2BitmapBase
/// @notice Shared fixture for the tests of the processed-ID bitmap.
/// @dev The bridge under test is the Ethereum bridge, receiving messages from Taiko. Its signal
/// service is `SignalService_WithoutProofVerification`, which accepts every proof. That is
/// deliberate: with signal verification out of the way, the bridge's own bookkeeping, the bitmap
/// and `messageStatus`, is the only thing between a message and the bridge's Ether. A test can
/// therefore present any message under any ID, including ones no source bridge would ever send,
/// and whatever stops it is the code under test.
/// @custom:security-contact security@taiko.xyz
abstract contract TestBridge2BitmapBase is TestBridge2Base {
    /// @dev The slot of `Bridge.messageStatus`, see `Bridge_Layout.sol`.
    uint256 internal constant MESSAGE_STATUS_SLOT = 252;

    /// @dev The slot of `Bridge._processedIds`, see `Bridge_Layout.sol`.
    uint256 internal constant PROCESSED_IDS_SLOT = 257;

    /// @dev The slot of `Bridge._clearedMessages`, see `Bridge_Layout.sol`.
    uint256 internal constant CLEARED_MESSAGES_SLOT = 258;

    /// @dev An expiry for `clearProcessedIds` that never passes, for the tests that are not about
    /// the expiry.
    uint64 internal constant NO_EXPIRY = type(uint64).max;

    /// @dev The Ether value of the messages built by `_taikoMessage`.
    uint256 internal constant VALUE = 1 ether;

    /// @dev Some non-empty proof bytes. The fixture's signal service accepts them like any other.
    bytes internal constant SOME_PROOF = hex"01";

    /// @dev A recipient whose rejection of Ether leaves a message RETRIABLE.
    MessageReceiver_RejectingUntilSwitched internal rejectingRecipient;

    /// @notice Deploys the fixture and the rejecting recipient.
    function setUp() public virtual override {
        super.setUp();
        rejectingRecipient = new MessageReceiver_RejectingUntilSwitched();
    }

    // ---------------------------------------------------------------
    // Fixture
    // ---------------------------------------------------------------

    /// @dev Deploys another bridge implementation with the fixture's settings.
    /// @return impl_ The implementation.
    function _newBridgeImpl() internal returns (address impl_) {
        impl_ = address(
            new Bridge(
                address(resolver),
                address(eSignalService),
                getQuotaManager(),
                getPauser(),
                getRecallEnabled()
            )
        );
    }

    /// @dev Registers a bridge for a second source chain, so that this bridge accepts its messages.
    /// @return otherChainId_ The ID of that chain.
    function _registerOtherSourceChain() internal returns (uint64 otherChainId_) {
        otherChainId_ = taikoChainId + 1;
        address otherBridge = randAddress();
        vm.prank(deployer);
        resolver.registerAddress(otherChainId_, "bridge", otherBridge);
    }

    /// @dev Builds a message from Taiko to Ethereum that carries 1 ether and no fee, owned by Bob
    /// on both chains. It has a gas limit, so a relayer may process it as well as Bob.
    /// @param _id The message ID, as the Taiko bridge would have assigned it.
    /// @param _to The recipient on Ethereum.
    /// @return message_ The message.
    function _taikoMessage(
        uint64 _id,
        address _to
    )
        internal
        view
        returns (IBridge.Message memory message_)
    {
        message_.id = _id;
        message_.gasLimit = 1_000_000;
        message_.from = Bob;
        message_.srcChainId = taikoChainId;
        message_.srcOwner = Bob;
        message_.destChainId = ethereumChainId;
        message_.destOwner = Bob;
        message_.to = _to;
        message_.value = VALUE;
    }

    /// @dev Returns an independent copy of a message, so that changing one of its fields does not
    /// change the original: a plain memory assignment would alias the two.
    /// @param _message The message to copy.
    /// @return copy_ The copy.
    function _copy(IBridge.Message memory _message)
        internal
        pure
        returns (IBridge.Message memory copy_)
    {
        copy_ = abi.decode(abi.encode(_message), (IBridge.Message));
    }

    // ---------------------------------------------------------------
    // Actions
    // ---------------------------------------------------------------

    /// @dev Processes a message on the Ethereum bridge without a proof.
    /// @param _message The message.
    /// @param _by The caller.
    /// @return status_ The status `processMessage` returned.
    function _process(
        IBridge.Message memory _message,
        address _by
    )
        internal
        returns (IBridge.Status status_)
    {
        vm.prank(_by);
        (status_,) = eBridge.processMessage(_message, FAKE_PROOF);
    }

    /// @dev Has a forged message with the given ID delivered: 1 ether of the bridge's Ether goes
    /// to David, and the ID is taken. The fixture's signal service accepts the missing proof.
    /// @param _id The message ID the forged message carries.
    /// @return forged_ The forged message.
    function _deliverForged(uint64 _id) internal returns (IBridge.Message memory forged_) {
        forged_ = _taikoMessage(_id, David);
        assertEq(uint8(_process(forged_, Carol)), uint8(IBridge.Status.DONE));
    }

    /// @dev Processes a message as the relayer Carol while recording the bridge's storage accesses.
    /// @param _message The message.
    /// @return status_ The status `processMessage` returned.
    /// @return reads_ The bridge slots the call read, in order. A written slot is listed too.
    /// @return writes_ The bridge slots the call wrote, in order.
    function _processRecordingAccesses(IBridge.Message memory _message)
        internal
        returns (IBridge.Status status_, bytes32[] memory reads_, bytes32[] memory writes_)
    {
        vm.record();
        vm.prank(Carol);
        (status_,) = eBridge.processMessage(_message, FAKE_PROOF);
        (reads_, writes_) = vm.accesses(address(eBridge));
    }

    /// @dev Has the relayer Carol deliver a message and asserts that the bridge wrote exactly one
    /// storage slot in doing so.
    /// @param _message The message.
    /// @param _slot The slot the bridge is expected to write.
    function _deliverWritingOnly(IBridge.Message memory _message, bytes32 _slot) internal {
        (IBridge.Status status,, bytes32[] memory writes) = _processRecordingAccesses(_message);
        assertEq(uint8(status), uint8(IBridge.Status.DONE), "status");
        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _slot, "written slot");
    }

    /// @dev Pauses the bridge as its owner.
    function _pause() internal {
        vm.prank(deployer);
        eBridge.pause();
    }

    /// @dev Unpauses the bridge as its owner.
    function _unpause() internal {
        vm.prank(deployer);
        eBridge.unpause();
    }

    /// @dev Releases the ID of a single message the way the owner does it on a chain where it
    /// acts on the bridge directly: pause, `clearProcessedIds`, unpause.
    /// @param _message The message whose ID is released.
    function _clear(IBridge.Message memory _message) internal {
        _clear(_one(_message));
    }

    /// @dev Releases the IDs of several messages: pause, `clearProcessedIds`, unpause, all as the
    /// bridge owner.
    /// @param _messages The messages whose IDs are released.
    function _clear(IBridge.Message[] memory _messages) internal {
        _pause();
        _clearWhilePaused(_messages);
        _unpause();
    }

    /// @dev Calls `clearProcessedIds` as the bridge owner with an expiry that never passes, without
    /// touching the pause state. The bridge has to be paused already for the call to go through.
    /// @param _messages The messages whose IDs are released.
    function _clearWhilePaused(IBridge.Message[] memory _messages) internal {
        _clearWhilePaused(_messages, NO_EXPIRY);
    }

    /// @dev Calls `clearProcessedIds` as the bridge owner, without touching the pause state. The
    /// bridge has to be paused already for the call to go through.
    /// @param _messages The messages whose IDs are released.
    /// @param _expiry The last timestamp at which the bridge accepts the call.
    function _clearWhilePaused(
        IBridge.Message[] memory _messages,
        uint64 _expiry
    )
        internal
    {
        vm.prank(deployer);
        eBridge.clearProcessedIds(_messages, _expiry);
    }

    /// @dev Expects the owner's release of a single message's ID to revert on the paused bridge,
    /// and unpauses the bridge again.
    /// @param _message The message.
    /// @param _error The selector of the expected error.
    function _expectClearRevert(IBridge.Message memory _message, bytes4 _error) internal {
        _expectClearRevert(_one(_message), _error);
    }

    /// @dev Expects the owner's release of several messages' IDs to revert on the paused bridge,
    /// and unpauses the bridge again. The release carries an expiry that never passes.
    /// @param _messages The messages.
    /// @param _error The selector of the expected error.
    function _expectClearRevert(
        IBridge.Message[] memory _messages,
        bytes4 _error
    )
        internal
    {
        _expectClearRevert(_messages, NO_EXPIRY, _error);
    }

    /// @dev Expects the owner's release of several messages' IDs to revert on the paused bridge,
    /// and unpauses the bridge again.
    /// @param _messages The messages.
    /// @param _expiry The last timestamp at which the bridge accepts the call.
    /// @param _error The selector of the expected error.
    function _expectClearRevert(
        IBridge.Message[] memory _messages,
        uint64 _expiry,
        bytes4 _error
    )
        internal
    {
        _pause();
        vm.expectRevert(_error);
        _clearWhilePaused(_messages, _expiry);
        _unpause();
    }

    /// @dev Marks a single message hash DONE through `invalidateMessages`, as the bridge owner.
    /// @param _hash The message hash.
    function _invalidate(bytes32 _hash) internal {
        vm.prank(deployer);
        eBridge.invalidateMessages(_oneHash(_hash));
    }

    /// @dev Wraps a message hash in an array of one.
    /// @param _hash The message hash.
    /// @return hashes_ The array.
    function _oneHash(bytes32 _hash) internal pure returns (bytes32[] memory hashes_) {
        hashes_ = new bytes32[](1);
        hashes_[0] = _hash;
    }

    /// @dev Wraps a message in an array of one.
    /// @param _message The message.
    /// @return messages_ The array.
    function _one(IBridge.Message memory _message)
        internal
        pure
        returns (IBridge.Message[] memory messages_)
    {
        messages_ = new IBridge.Message[](1);
        messages_[0] = _message;
    }

    /// @dev Writes a `messageStatus` entry straight into the bridge's storage, leaving the bitmap
    /// alone. This is the record of a message that was processed before the bitmap existed: the
    /// earlier implementation kept one status entry per received message, in the same mapping,
    /// and nothing else.
    /// @param _message The message.
    /// @param _status The status to record for its hash.
    function _storeLegacyStatus(
        IBridge.Message memory _message,
        IBridge.Status _status
    )
        internal
    {
        bytes32 hash = eBridge.hashMessage(_message);
        vm.store(address(eBridge), _statusSlot(hash), bytes32(uint256(_status)));
        assertEq(uint8(eBridge.messageStatus(hash)), uint8(_status), "legacy status not stored");
    }

    // ---------------------------------------------------------------
    // Assertions
    // ---------------------------------------------------------------

    /// @dev Expects `processMessage` to revert for the given caller and proof.
    /// @param _message The message.
    /// @param _by The caller.
    /// @param _proof The proof.
    /// @param _error The selector of the expected error.
    function _expectProcessRevert(
        IBridge.Message memory _message,
        address _by,
        bytes memory _proof,
        bytes4 _error
    )
        internal
    {
        vm.expectRevert(_error);
        vm.prank(_by);
        eBridge.processMessage(_message, _proof);
    }

    /// @dev Asserts that the message cannot be processed: not by its owner, not by a relayer,
    /// with or without proof bytes, and without the bridge paying anything out.
    /// @param _message The message.
    function _assertNotProcessable(IBridge.Message memory _message) internal {
        uint256 balance = address(eBridge).balance;

        address[2] memory callers = [_message.destOwner, Carol];
        for (uint256 i; i < callers.length; ++i) {
            _expectProcessRevert(_message, callers[i], FAKE_PROOF, Bridge.B_INVALID_STATUS.selector);
            _expectProcessRevert(_message, callers[i], SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
        }

        assertEq(address(eBridge).balance, balance, "bridge balance");
    }

    /// @dev Asserts that the message can be neither retried nor failed, by its owner or by a
    /// relayer, that the bridge has sent no failure signal for it, and that no Ether moved.
    /// @param _message The message.
    function _assertNotRetriableOrFailable(IBridge.Message memory _message) internal {
        uint256 balance = address(eBridge).balance;

        address[2] memory callers = [_message.destOwner, Carol];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            eBridge.retryMessage(_message, false);

            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            eBridge.retryMessage(_message, true);
        }

        // Only the owner gets past the permission check of `failMessage`.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_message.destOwner);
        eBridge.failMessage(_message);

        assertFalse(
            eSignalService.isSignalSent(
                address(eBridge), eBridge.signalForFailedMessage(eBridge.hashMessage(_message))
            ),
            "failure signal sent"
        );
        assertEq(address(eBridge).balance, balance, "bridge balance");
    }

    /// @dev Asserts both records the Ethereum bridge keeps of a message, the `messageStatus` entry
    /// of its hash and the bit of its ID in the bitmap, and that `getMessageStatus` reports what
    /// follows from the two: the entry if there is one, otherwise DONE if the ID is marked and the
    /// message is destined for this chain, otherwise NEW.
    /// @param _message The message.
    /// @param _status The expected `messageStatus` entry.
    /// @param _marked Whether the message's ID is expected to be marked in the bitmap.
    function _assertRecord(
        IBridge.Message memory _message,
        IBridge.Status _status,
        bool _marked
    )
        internal
        view
    {
        bytes32 hash = eBridge.hashMessage(_message);
        assertEq(uint8(eBridge.messageStatus(hash)), uint8(_status), "messageStatus");
        assertEq(_isMarked(_message.srcChainId, _message.id), _marked, "bit of the message ID");

        IBridge.Status reported = _status;
        if (_status == IBridge.Status.NEW && _marked && _message.destChainId == ethereumChainId) {
            reported = IBridge.Status.DONE;
        }
        // The bridge answers for the chain it runs on.
        assertEq(block.chainid, ethereumChainId, "not on Ethereum");
        assertEq(uint8(eBridge.getMessageStatus(_message)), uint8(reported), "getMessageStatus");
    }

    // ---------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------

    /// @dev Returns the storage slot of the `messageStatus` entry of a message hash.
    /// @param _hash The message hash.
    /// @return slot_ The slot.
    function _statusSlot(bytes32 _hash) internal pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(_hash, MESSAGE_STATUS_SLOT));
    }

    /// @dev Returns the storage slot in which the bridge records that `clearProcessedIds` has
    /// handled a message hash.
    /// @param _hash The message hash.
    /// @return slot_ The slot.
    function _clearedSlot(bytes32 _hash) internal pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(_hash, CLEARED_MESSAGES_SLOT));
    }

    /// @dev Reads from the Ethereum bridge's storage whether `clearProcessedIds` has handled a
    /// message. The bridge has no view for it.
    /// @param _message The message.
    /// @return cleared_ True if the message's hash is recorded as cleared.
    function _isCleared(IBridge.Message memory _message) internal view returns (bool cleared_) {
        bytes32 value = vm.load(address(eBridge), _clearedSlot(eBridge.hashMessage(_message)));
        assertTrue(value == bytes32(0) || value == bytes32(uint256(1)), "cleared flag");
        cleared_ = value != bytes32(0);
    }

    /// @dev Returns the storage slot of the bitmap word that holds the bit of a message ID.
    /// @param _srcChainId The source chain ID of the message.
    /// @param _id The message ID.
    /// @return slot_ The slot.
    function _wordSlot(uint64 _srcChainId, uint64 _id) internal pure returns (bytes32 slot_) {
        bytes32 wordsSlot = keccak256(abi.encode(uint256(_srcChainId), PROCESSED_IDS_SLOT));
        slot_ = keccak256(abi.encode(uint256(_id) >> 8, wordsSlot));
    }

    /// @dev Returns the bit of a message ID within its bitmap word.
    /// @param _id The message ID.
    /// @return bit_ The word with only that bit set.
    function _bit(uint64 _id) internal pure returns (uint256 bit_) {
        bit_ = uint256(1) << (uint256(_id) & 255);
    }

    /// @dev Reads the bitmap word that holds the bit of a message ID from the Ethereum bridge's
    /// storage.
    /// @param _srcChainId The source chain ID of the message.
    /// @param _id The message ID.
    /// @return word_ The word.
    function _word(uint64 _srcChainId, uint64 _id) internal view returns (uint256 word_) {
        word_ = uint256(vm.load(address(eBridge), _wordSlot(_srcChainId, _id)));
    }

    /// @dev Reads from the Ethereum bridge's storage whether the bitmap has a message ID marked.
    /// The bridge has no view for the bit alone: `getMessageStatus` shows it only for a message
    /// that has no `messageStatus` entry and is destined for the bridge's chain.
    /// @param _srcChainId The source chain ID of the message.
    /// @param _id The message ID.
    /// @return marked_ True if the bit of the ID is set.
    function _isMarked(uint64 _srcChainId, uint64 _id) internal view returns (bool marked_) {
        marked_ = _isMarked(eBridge, _srcChainId, _id);
    }

    /// @dev Reads from a bridge's storage whether its bitmap has a message ID marked.
    /// @param _bridge The bridge.
    /// @param _srcChainId The source chain ID of the message.
    /// @param _id The message ID.
    /// @return marked_ True if the bit of the ID is set.
    function _isMarked(
        Bridge _bridge,
        uint64 _srcChainId,
        uint64 _id
    )
        internal
        view
        returns (bool marked_)
    {
        uint256 word = uint256(vm.load(address(_bridge), _wordSlot(_srcChainId, _id)));
        marked_ = word & _bit(_id) != 0;
    }

    /// @dev Returns whether a list of slots contains a slot.
    /// @param _slots The list.
    /// @param _slot The slot to look for.
    /// @return found_ True if the list contains the slot.
    function _contains(
        bytes32[] memory _slots,
        bytes32 _slot
    )
        internal
        pure
        returns (bool found_)
    {
        for (uint256 i; i < _slots.length; ++i) {
            if (_slots[i] == _slot) return true;
        }
    }
}
