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

    /// @dev The value of `cutoffMessageId` and `legacyStatusCheckEndId` that existing deployments
    /// pass: no realistic message ID reaches it.
    uint64 internal constant NEVER = type(uint64).max;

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

    /// @dev Deploys a bridge implementation with the given bitmap parameters and the fixture's
    /// other settings.
    /// @param _cutoffMessageId The implementation's `cutoffMessageId`.
    /// @param _legacyStatusCheckEndId The implementation's `legacyStatusCheckEndId`.
    /// @return impl_ The implementation.
    function _newBridgeImpl(
        uint64 _cutoffMessageId,
        uint64 _legacyStatusCheckEndId
    )
        internal
        returns (address impl_)
    {
        impl_ = address(
            new Bridge(
                address(resolver),
                address(eSignalService),
                getQuotaManager(),
                getPauser(),
                getRecallEnabled(),
                _cutoffMessageId,
                _legacyStatusCheckEndId
            )
        );
    }

    /// @dev Upgrades the bridge proxy to an implementation, keeping its storage.
    /// @param _impl The implementation.
    function _upgradeBridgeTo(address _impl) internal {
        vm.prank(deployer);
        eBridge.upgradeTo(_impl);
    }

    /// @dev Upgrades the bridge proxy to a new implementation with the given bitmap parameters,
    /// keeping its storage.
    /// @param _cutoffMessageId The implementation's `cutoffMessageId`.
    /// @param _legacyStatusCheckEndId The implementation's `legacyStatusCheckEndId`.
    function _upgradeBridge(
        uint64 _cutoffMessageId,
        uint64 _legacyStatusCheckEndId
    )
        internal
    {
        _upgradeBridgeTo(_newBridgeImpl(_cutoffMessageId, _legacyStatusCheckEndId));
        assertEq(eBridge.cutoffMessageId(), _cutoffMessageId);
        assertEq(eBridge.legacyStatusCheckEndId(), _legacyStatusCheckEndId);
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

    /// @dev Asserts that the message cannot be processed again: not by its owner, not by a relayer,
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

    /// @dev Asserts both views of a message's status: the raw `messageStatus` entry of its hash and
    /// what `getMessageStatus` reports.
    /// @param _message The message.
    /// @param _raw The expected `messageStatus` entry.
    /// @param _reported The expected `getMessageStatus` answer.
    function _assertStatus(
        IBridge.Message memory _message,
        IBridge.Status _raw,
        IBridge.Status _reported
    )
        internal
        view
    {
        bytes32 hash = eBridge.hashMessage(_message);
        assertEq(uint8(eBridge.messageStatus(hash)), uint8(_raw), "messageStatus");
        assertEq(uint8(eBridge.getMessageStatus(_message)), uint8(_reported), "getMessageStatus");
    }

    /// @dev Returns the storage slot of the `messageStatus` entry of a message hash.
    /// @param _hash The message hash.
    /// @return slot_ The slot.
    function _statusSlot(bytes32 _hash) internal pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(_hash, MESSAGE_STATUS_SLOT));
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

    /// @dev Reads the bitmap word that holds the bit of a message ID from the bridge's storage.
    /// @param _srcChainId The source chain ID of the message.
    /// @param _id The message ID.
    /// @return word_ The word.
    function _word(uint64 _srcChainId, uint64 _id) internal view returns (uint256 word_) {
        word_ = uint256(vm.load(address(eBridge), _wordSlot(_srcChainId, _id)));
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
