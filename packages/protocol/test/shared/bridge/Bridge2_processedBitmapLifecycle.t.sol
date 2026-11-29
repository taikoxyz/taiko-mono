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
/// counter, are claimed on a Taiko bridge whose cutoff they cross, and are recalled on Ethereum.
/// @dev Unlike the other bitmap tests, signal verification is real here. Both chains run
/// `SignalService_ReadingRemoteStorageWithCache`, so a claim on Taiko needs the Ethereum bridge to
/// really have sent the message, and a recall on Ethereum needs the Taiko bridge to really have
/// sent the failure signal. The merkle proof itself is replaced by a read of the other signal
/// service's storage.
/// @dev The Taiko bridge counts Ethereum's message IDs against a cutoff of 2. The Ethereum bridge
/// runs with a cutoff of 0, which counts Taiko's IDs and must not affect the messages it sends.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapLifecycle is TestBridge2BitmapBase {
    /// @dev The Taiko bridge's cutoff for Ethereum's message IDs.
    uint64 private constant CUTOFF = 2;

    /// @dev The slot that holds `Bridge.nextMessageId` in its second 8 bytes, see
    /// `Bridge_Layout.sol`.
    uint256 private constant NEXT_MESSAGE_ID_SLOT = 251;

    SignalService private tSignalService;
    Bridge private taikoBridge;

    /// @notice Deploys the fixture and puts the Ethereum bridge on a bitmap implementation too.
    function setUp() public override {
        super.setUp();
        _upgradeBridge(0, NEVER);
    }

    /// @dev Links the two signal services in both directions and deploys the Taiko bridge.
    function setUpOnTaiko() internal override {
        tSignalService = registerSignalService(
            SignalService(
                deploy({
                    name: "",
                    impl: _newCachingSignalService(address(eSignalService)),
                    data: abi.encodeCall(SignalService.init, (deployer))
                })
            )
        );
        eSignalService.upgradeTo(_newCachingSignalService(address(tSignalService)));

        taikoBridge = deployBridge(
            address(
                new Bridge(
                    address(resolver),
                    address(tSignalService),
                    address(0),
                    address(0),
                    true,
                    CUTOFF,
                    NEVER
                )
            )
        );
        vm.deal(address(taikoBridge), 10_000 ether);
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    /// @notice Messages numbered by the Ethereum bridge cross the Taiko bridge's cutoff: the IDs 0
    /// and 1 are recorded in `messageStatus`, the IDs 2 and 3 share one bitmap word, and every one
    /// of them is claimed once and only once.
    function test_processMessage_SequentialIdsFromTheSourceBridgeCrossTheCutoff() public {
        IBridge.Message[4] memory sent;
        for (uint256 i; i < sent.length; ++i) {
            sent[i] = _send(Bob, Zachary);
            assertEq(sent[i].id, i);
        }
        bytes32 wordSlot = _wordSlot(ethereumChainId, CUTOFF);

        // Unproven, a message is not claimed on either side of the cutoff.
        _expectProcessRevert(sent[0], FAKE_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectProcessRevert(sent[2], FAKE_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);

        for (uint256 i; i < sent.length; ++i) {
            bytes32 hash = taikoBridge.hashMessage(sent[i]);
            bytes32[] memory writes = _processOnTaiko(sent[i], IBridge.Status.DONE);
            assertEq(writes.length, 1, "bridge storage writes");

            if (sent[i].id < CUTOFF) {
                assertEq(writes[0], _statusSlot(hash), "written slot below the cutoff");
                _assertTaikoStatus(sent[i], IBridge.Status.DONE, IBridge.Status.DONE);
            } else {
                assertEq(writes[0], wordSlot, "written slot at or above the cutoff");
                _assertTaikoStatus(sent[i], IBridge.Status.NEW, IBridge.Status.DONE);
            }
        }

        assertEq(vm.load(address(taikoBridge), wordSlot), bytes32(_bit(2) | _bit(3)));
        assertEq(Zachary.balance, 4 * VALUE);

        for (uint256 i; i < sent.length; ++i) {
            _expectProcessRevert(sent[i], SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
            _expectProcessRevert(sent[i], FAKE_PROOF, Bridge.B_INVALID_STATUS.selector);
        }
        assertEq(Zachary.balance, 4 * VALUE);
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
        assertEq(first.id, CUTOFF);
        _processOnTaiko(first, IBridge.Status.DONE);

        // Rewind the Ethereum bridge's counter and send another message under the same ID.
        vm.store(address(eBridge), bytes32(NEXT_MESSAGE_ID_SLOT), bytes32(uint256(CUTOFF) << 64));
        assertEq(eBridge.nextMessageId(), CUTOFF);
        IBridge.Message memory second = _send(David, David);
        assertEq(second.id, first.id);
        assertTrue(taikoBridge.hashMessage(second) != taikoBridge.hashMessage(first));
        uint256 taikoBalance = address(taikoBridge).balance;

        // The second message really is provable on Taiko, and is refused on its ID alone.
        vm.chainId(taikoChainId);
        assertTrue(taikoBridge.isMessageReceived(second, SOME_PROOF));
        vm.chainId(ethereumChainId);
        _expectProcessRevert(second, SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
        _assertTaikoStatus(second, IBridge.Status.NEW, IBridge.Status.DONE);
        _assertNotFailableOrRetriableOnTaiko(second, David);

        // Never failed on Taiko, it cannot be recalled on Ethereum either.
        _expectRecallRevert(second, SOME_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        assertEq(David.balance, 0);
        assertEq(address(taikoBridge).balance, taikoBalance);
    }

    // ---------------------------------------------------------------
    // recallMessage
    // ---------------------------------------------------------------

    /// @notice A message that was delivered on the bitmap cannot be recalled on its source chain:
    /// the destination bridge refuses to fail it, so the failure signal a recall has to verify
    /// never exists, and the sender gets no refund on top of the delivery.
    function test_recallMessage_RevertWhen_MessageWasDeliveredOnTheBitmap() public {
        _send(Bob, Zachary);
        _send(Bob, Zachary);
        IBridge.Message memory sent = _send(Bob, Zachary);
        bytes32 hash = eBridge.hashMessage(sent);
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        assertEq(sent.id, CUTOFF);
        uint256 ethereumBalance = address(eBridge).balance;

        _processOnTaiko(sent, IBridge.Status.DONE);
        _assertTaikoStatus(sent, IBridge.Status.NEW, IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);

        // Delivered on Taiko, the message cannot be failed there, and no failure signal exists.
        _assertNotFailableOrRetriableOnTaiko(sent, Bob);
        assertFalse(eBridge.isMessageFailed(sent, SOME_PROOF));
        assertFalse(eBridge.isMessageFailed(sent, FAKE_PROOF));

        // Nor can anyone cache that signal on Ethereum to get around the proof.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        eSignalService.proveSignalReceived(
            taikoChainId, address(taikoBridge), failureSignal, SOME_PROOF
        );

        _expectRecallRevert(sent, SOME_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectRecallRevert(sent, FAKE_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);

        _assertStatus(sent, IBridge.Status.NEW, IBridge.Status.NEW);
        assertEq(Bob.balance, 0, "sender was refunded");
        assertEq(address(eBridge).balance, ethereumBalance, "source bridge balance");
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice On its source chain a message is tracked in `messageStatus` whatever its ID: the
    /// Ethereum bridge's cutoff counts Taiko's IDs, so recalling one of its own messages with an ID
    /// at or above that cutoff writes the status entry and no bitmap word, and `getMessageStatus`
    /// reports NEW and then RECALLED there, and FAILED on Taiko.
    function test_recallMessage_SourceSideUsesMessageStatusAtOrAboveCutoff() public {
        _send(Bob, Zachary);
        _send(Bob, Zachary);
        IBridge.Message memory sent = _send(Bob, address(rejectingRecipient));
        bytes32 hash = eBridge.hashMessage(sent);
        assertEq(sent.id, CUTOFF);
        assertGe(sent.id, eBridge.cutoffMessageId());
        _assertStatus(sent, IBridge.Status.NEW, IBridge.Status.NEW);

        // Taiko: the delivery fails, which sets the bit and the RETRIABLE entry, and Bob gives up.
        bytes32[] memory writes = _processOnTaiko(sent, IBridge.Status.RETRIABLE);
        assertEq(writes.length, 2, "bridge storage writes");
        assertEq(writes[0], _wordSlot(ethereumChainId, CUTOFF));
        assertEq(writes[1], _statusSlot(hash));
        _assertTaikoStatus(sent, IBridge.Status.RETRIABLE, IBridge.Status.RETRIABLE);

        vm.chainId(taikoChainId);
        vm.prank(Bob);
        taikoBridge.failMessage(sent);
        vm.chainId(ethereumChainId);
        _assertTaikoStatus(sent, IBridge.Status.FAILED, IBridge.Status.FAILED);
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
        _assertStatus(sent, IBridge.Status.RECALLED, IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);

        _expectRecallRevert(sent, SOME_PROOF, Bridge.B_INVALID_STATUS.selector);
        assertEq(Bob.balance, VALUE);
        _assertTaikoStatus(sent, IBridge.Status.FAILED, IBridge.Status.FAILED);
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
        (IBridge.Status status,) = taikoBridge.processMessage(_sent, SOME_PROOF);
        (, writes_) = vm.accesses(address(taikoBridge));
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
            taikoBridge.processMessage(_sent, _proof);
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
        taikoBridge.failMessage(_sent);

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_owner);
        taikoBridge.retryMessage(_sent, false);

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_owner);
        taikoBridge.retryMessage(_sent, true);

        assertFalse(
            tSignalService.isSignalSent(
                address(taikoBridge),
                taikoBridge.signalForFailedMessage(taikoBridge.hashMessage(_sent))
            ),
            "failure signal sent on Taiko"
        );
    }

    /// @dev Asserts both views of a message's status on the Taiko bridge.
    /// @param _sent The message.
    /// @param _raw The expected `messageStatus` entry.
    /// @param _reported The expected `getMessageStatus` answer.
    function _assertTaikoStatus(
        IBridge.Message memory _sent,
        IBridge.Status _raw,
        IBridge.Status _reported
    )
        private
        onTaiko
    {
        bytes32 hash = taikoBridge.hashMessage(_sent);
        assertEq(uint8(taikoBridge.messageStatus(hash)), uint8(_raw), "messageStatus on Taiko");
        assertEq(
            uint8(taikoBridge.getMessageStatus(_sent)),
            uint8(_reported),
            "getMessageStatus on Taiko"
        );
    }
}
