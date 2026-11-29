// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import {
    SignalService_ReadingRemoteStorageWithCache
} from "test/shared/helpers/SignalService_ReadingRemoteStorageWithCache.sol";

/// @title TestBridge2_processedBitmapLifecycle
/// @notice The bitmap between two real bridges: messages get their IDs from the Ethereum bridge's
/// counter, are claimed on a Taiko bridge, and are recalled on Ethereum.
/// @dev Unlike the other bitmap tests, signal verification is real here. Both chains run
/// `SignalService_ReadingRemoteStorageWithCache`, so a claim on Taiko needs the Ethereum bridge to
/// really have sent the message, and a recall on Ethereum needs the Taiko bridge to really have
/// sent the failure signal. The merkle proof itself is replaced by a read of the other signal
/// service's storage.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapLifecycle is TestBridge2BitmapBase {
    /// @dev The slot that holds `Bridge.nextMessageId` in its second 8 bytes, see
    /// `Bridge_Layout.sol`.
    uint256 private constant _NEXT_MESSAGE_ID_SLOT = 251;

    SignalService private _tSignalService;
    Bridge private _taikoBridge;

    /// @dev Links the two signal services in both directions and deploys the Taiko bridge.
    function setUpOnTaiko() internal override {
        _tSignalService = registerSignalService(
            SignalService(
                deploy({
                    name: "",
                    impl: _newCachingSignalService(address(eSignalService)),
                    data: abi.encodeCall(SignalService.init, (deployer))
                })
            )
        );
        eSignalService.upgradeTo(_newCachingSignalService(address(_tSignalService)));

        _taikoBridge = deployBridge(
            address(
                new Bridge(
                    address(resolver), address(_tSignalService), address(0), address(0), true
                )
            )
        );
        vm.deal(address(_taikoBridge), 10_000 ether);
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    /// @notice Messages numbered by the Ethereum bridge's counter share one bitmap word on the
    /// Taiko bridge: each claim writes that one slot and nothing else, and every message is
    /// claimed once and only once. The Ethereum bridge, which sent them, records nothing.
    function test_processMessage_SequentialIdsFromTheSourceBridgeShareOneWord() public {
        IBridge.Message[4] memory sent;
        for (uint256 i; i < sent.length; ++i) {
            sent[i] = _send(Bob, Zachary);
            assertEq(sent[i].id, i);
        }
        bytes32 wordSlot = _wordSlot(ethereumChainId, 0);

        // Unproven, a message is not claimed and leaves no record.
        _expectProcessRevert(sent[0], FAKE_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _assertTaikoRecord(sent[0], IBridge.Status.NEW, false);

        uint256 expected;
        for (uint256 i; i < sent.length; ++i) {
            bytes32[] memory writes = _processOnTaiko(sent[i], IBridge.Status.DONE);
            assertEq(writes.length, 1, "bridge storage writes");
            assertEq(writes[0], wordSlot, "written slot");

            expected |= _bit(sent[i].id);
            assertEq(vm.load(address(_taikoBridge), wordSlot), bytes32(expected), "bitmap word");
            _assertTaikoRecord(sent[i], IBridge.Status.NEW, true);
        }

        assertEq(expected, 15);
        assertEq(Zachary.balance, 4 * VALUE);

        for (uint256 i; i < sent.length; ++i) {
            _expectProcessRevert(sent[i], SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
            _expectProcessRevert(sent[i], FAKE_PROOF, Bridge.B_INVALID_STATUS.selector);

            // On its source chain the message has no record of either kind.
            _assertRecord(sent[i], IBridge.Status.NEW, false);
            assertFalse(_isMarked(taikoChainId, sent[i].id));
        }
        assertEq(Zachary.balance, 4 * VALUE);
        assertEq(_word(ethereumChainId, 0), 0, "source bridge's word under its own chain ID");
        assertEq(_word(taikoChainId, 0), 0, "source bridge's word under Taiko's ID");
    }

    /// @notice SIMULATED SOURCE FAULT: if the source bridge ever assigned a processed ID to a
    /// second message, that message would be provable and still could not be claimed, failed or
    /// recalled. The destination bridge pays nothing twice; the second sender's Ether stays locked
    /// on the source chain.
    /// @dev A correct source bridge never reuses an ID; the test rewinds its counter to get there.
    /// It shows which way an ID collision fails, and that the bitmap rests on the source bridge
    /// numbering each chain's messages once: the bitmap is keyed by source chain, not by source
    /// bridge address.
    function test_processMessage_RevertWhen_SourceBridgeReusesAProcessedId() public {
        _send(Bob, Zachary);
        _send(Bob, Zachary);
        IBridge.Message memory first = _send(Bob, Zachary);
        assertEq(first.id, 2);
        _processOnTaiko(first, IBridge.Status.DONE);

        // Rewind the Ethereum bridge's counter and send another message under the same ID.
        vm.store(address(eBridge), bytes32(_NEXT_MESSAGE_ID_SLOT), bytes32(uint256(first.id) << 64));
        assertEq(eBridge.nextMessageId(), first.id);
        IBridge.Message memory second = _send(David, David);
        assertEq(second.id, first.id);
        assertTrue(_taikoBridge.hashMessage(second) != _taikoBridge.hashMessage(first));
        uint256 taikoBalance = address(_taikoBridge).balance;

        // The second message really is provable on Taiko, and is refused on its ID alone.
        vm.chainId(taikoChainId);
        assertTrue(_taikoBridge.isMessageReceived(second, SOME_PROOF));
        vm.chainId(ethereumChainId);
        _expectProcessRevert(second, SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
        _assertTaikoRecord(second, IBridge.Status.NEW, true);
        _assertNotFailableOrRetriableOnTaiko(second, David);

        // Never failed on Taiko, it cannot be recalled on Ethereum either.
        _expectRecallRevert(second, SOME_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        assertEq(David.balance, 0);
        assertEq(address(_taikoBridge).balance, taikoBalance);
    }

    // ---------------------------------------------------------------
    // recallMessage
    // ---------------------------------------------------------------

    /// @notice A message that was delivered cannot be recalled on its source chain: it has no
    /// status entry on the destination, but the destination bridge still refuses to fail it, so
    /// the failure signal a recall has to verify never exists, and the sender gets no refund on
    /// top of the delivery.
    function test_recallMessage_RevertWhen_MessageWasDeliveredOnTheBitmap() public {
        IBridge.Message memory sent = _send(Bob, Zachary);
        bytes32 hash = eBridge.hashMessage(sent);
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        uint256 ethereumBalance = address(eBridge).balance;

        _processOnTaiko(sent, IBridge.Status.DONE);
        _assertTaikoRecord(sent, IBridge.Status.NEW, true);
        assertEq(Zachary.balance, VALUE);

        // Delivered on Taiko, the message cannot be failed there, and no failure signal exists.
        _assertNotFailableOrRetriableOnTaiko(sent, Bob);
        assertFalse(eBridge.isMessageFailed(sent, SOME_PROOF));
        assertFalse(eBridge.isMessageFailed(sent, FAKE_PROOF));

        // Nor can anyone cache that signal on Ethereum to get around the proof.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        eSignalService.proveSignalReceived(
            taikoChainId, address(_taikoBridge), failureSignal, SOME_PROOF
        );

        _expectRecallRevert(sent, SOME_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectRecallRevert(sent, FAKE_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);

        _assertRecord(sent, IBridge.Status.NEW, false);
        assertEq(Bob.balance, 0, "sender was refunded");
        assertEq(address(eBridge).balance, ethereumBalance, "source bridge balance");
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice On its source chain a message is tracked in `messageStatus` only: recalling a
    /// message that failed on Taiko writes the status entry on Ethereum and no bitmap word, and
    /// its ID stays unmarked there, while on Taiko the message has both records. Each bridge
    /// reports its own half of the message's life: RECALLED on Ethereum, FAILED on Taiko.
    function test_recallMessage_SourceSideWritesOnlyTheMessageStatus() public {
        IBridge.Message memory sent = _send(Bob, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(sent);
        _assertRecord(sent, IBridge.Status.NEW, false);

        // Taiko: the delivery fails, which sets the bit and the RETRIABLE entry, and Bob gives up.
        bytes32[] memory writes = _processOnTaiko(sent, IBridge.Status.RETRIABLE);
        assertEq(writes.length, 2, "bridge storage writes");
        assertEq(writes[0], _wordSlot(ethereumChainId, sent.id));
        assertEq(writes[1], _statusSlot(hash));
        _assertTaikoRecord(sent, IBridge.Status.RETRIABLE, true);

        vm.chainId(taikoChainId);
        vm.prank(Bob);
        _taikoBridge.failMessage(sent);
        vm.chainId(ethereumChainId);
        _assertTaikoRecord(sent, IBridge.Status.FAILED, true);
        _expectProcessRevert(sent, SOME_PROOF, Bridge.B_INVALID_STATUS.selector);

        // Ethereum: the recall verifies the failure signal and records RECALLED by hash.
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RECALLED);
        vm.record();
        vm.prank(Carol);
        eBridge.recallMessage(sent, SOME_PROOF);
        (, writes) = vm.accesses(address(eBridge));

        assertEq(writes.length, 1, "bridge storage writes");
        assertEq(writes[0], _statusSlot(hash), "written slot");
        assertEq(_word(ethereumChainId, sent.id), 0, "bitmap word under this chain's ID");
        assertEq(_word(taikoChainId, sent.id), 0, "bitmap word under Taiko's ID");
        _assertRecord(sent, IBridge.Status.RECALLED, false);
        assertFalse(_isMarked(taikoChainId, sent.id));
        assertEq(uint8(eBridge.getMessageStatus(sent)), uint8(IBridge.Status.RECALLED));
        assertEq(Bob.balance, VALUE);

        _expectRecallRevert(sent, SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
        assertEq(Bob.balance, VALUE);
        _assertTaikoRecord(sent, IBridge.Status.FAILED, true);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Deploys an implementation of the caching signal service double.
    /// @param _remote The signal service on the other chain, whose storage it reads.
    /// @return impl_ The implementation.
    function _newCachingSignalService(address _remote) private returns (address impl_) {
        impl_ = address(
            new SignalService_ReadingRemoteStorageWithCache(address(this), _remote, address(0))
        );
    }

    /// @dev Sends 1 ether from Ethereum to Taiko through the Ethereum bridge, which assigns the
    /// message its next ID. The message has a gas limit, so a relayer may process it.
    /// @param _owner The sender, who owns the message on both chains and ends up with no Ether.
    /// @param _to The recipient on Taiko.
    /// @return sent_ The message as sent.
    function _send(
        address _owner,
        address _to
    )
        private
        returns (IBridge.Message memory sent_)
    {
        IBridge.Message memory message = _l1ToL2Message(_owner, VALUE);
        message.to = _to;
        message.gasLimit = 1_000_000;

        vm.deal(_owner, VALUE);
        vm.prank(_owner);
        (, sent_) = eBridge.sendMessage{ value: VALUE }(message);
    }

    /// @dev Has the relayer Carol process a message on Taiko with a proof.
    /// @param _sent The message.
    /// @param _expected The status the claim is expected to return.
    /// @return writes_ The slots of the Taiko bridge that the claim wrote, in order.
    function _processOnTaiko(
        IBridge.Message memory _sent,
        IBridge.Status _expected
    )
        private
        onTaiko
        returns (bytes32[] memory writes_)
    {
        vm.record();
        vm.prank(Carol);
        (IBridge.Status status,) = _taikoBridge.processMessage(_sent, SOME_PROOF);
        (, writes_) = vm.accesses(address(_taikoBridge));
        assertEq(uint8(status), uint8(_expected), "status");
    }

    /// @dev Expects a claim on Taiko to revert, for the relayer Carol and for the message owner.
    /// @param _sent The message.
    /// @param _proof The proof.
    /// @param _error The selector of the expected error.
    function _expectProcessRevert(
        IBridge.Message memory _sent,
        bytes memory _proof,
        bytes4 _error
    )
        private
        onTaiko
    {
        address[2] memory callers = [Carol, _sent.destOwner];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(_error);
            vm.prank(callers[i]);
            _taikoBridge.processMessage(_sent, _proof);
        }
    }

    /// @dev Expects a recall on Ethereum to revert.
    /// @param _sent The message.
    /// @param _proof The proof of the failure signal.
    /// @param _error The selector of the expected error.
    function _expectRecallRevert(
        IBridge.Message memory _sent,
        bytes memory _proof,
        bytes4 _error
    )
        private
    {
        vm.expectRevert(_error);
        vm.prank(Carol);
        eBridge.recallMessage(_sent, _proof);
    }

    /// @dev Asserts that a message can be neither failed nor retried on Taiko, and that the Taiko
    /// bridge has sent no failure signal for it.
    /// @param _sent The message.
    /// @param _owner The owner of the message on Taiko.
    function _assertNotFailableOrRetriableOnTaiko(
        IBridge.Message memory _sent,
        address _owner
    )
        private
        onTaiko
    {
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_owner);
        _taikoBridge.failMessage(_sent);

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_owner);
        _taikoBridge.retryMessage(_sent, false);

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_owner);
        _taikoBridge.retryMessage(_sent, true);

        assertFalse(
            _tSignalService.isSignalSent(
                address(_taikoBridge),
                _taikoBridge.signalForFailedMessage(_taikoBridge.hashMessage(_sent))
            ),
            "failure signal sent on Taiko"
        );
    }

    /// @dev Asserts both records the Taiko bridge keeps of a message it received, and that its
    /// `getMessageStatus`, asked on Taiko, reports what follows from them: the `messageStatus`
    /// entry if there is one, otherwise DONE if the ID is marked, otherwise NEW.
    /// @param _sent The message, destined for Taiko.
    /// @param _status The expected `messageStatus` entry.
    /// @param _marked Whether the message's ID is expected to be marked in the bitmap.
    function _assertTaikoRecord(
        IBridge.Message memory _sent,
        IBridge.Status _status,
        bool _marked
    )
        private
        onTaiko
    {
        bytes32 hash = _taikoBridge.hashMessage(_sent);
        assertEq(uint8(_taikoBridge.messageStatus(hash)), uint8(_status), "messageStatus on Taiko");
        assertEq(
            _isMarked(_taikoBridge, _sent.srcChainId, _sent.id),
            _marked,
            "bit of the message ID on Taiko"
        );

        IBridge.Status reported =
            _status == IBridge.Status.NEW && _marked ? IBridge.Status.DONE : _status;
        assertEq(
            uint8(_taikoBridge.getMessageStatus(_sent)),
            uint8(reported),
            "getMessageStatus on Taiko"
        );
    }
}
