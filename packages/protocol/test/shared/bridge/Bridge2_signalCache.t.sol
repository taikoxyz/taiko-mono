// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2Base } from "./TestBridge2Base.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import {
    SignalService_ReadingRemoteStorageWithCache
} from "test/shared/helpers/SignalService_ReadingRemoteStorageWithCache.sol";

/// @dev A recipient that rejects Ether until told otherwise, so a delivery to it can be made to
/// fail and later to succeed.
contract SwitchableEtherRecipient {
    bool public rejecting = true;

    /// @notice Sets whether the recipient rejects Ether.
    /// @param _rejecting True to reject Ether transfers, false to accept them.
    function setRejecting(bool _rejecting) external {
        rejecting = _rejecting;
    }

    /// @notice Accepts Ether unless the recipient is set to reject it.
    receive() external payable {
        require(!rejecting, "rejected");
    }
}

/// @dev The bridge checks signals read-only: `processMessage` and `recallMessage` call the signal
/// service's `verifySignalReceived`, never `proveSignalReceived`, so they leave its received-signal
/// cache unwritten. Both record the message in the same call, `processMessage` under its ID in the
/// processed-ID bitmap and `recallMessage` in `messageStatus`, and nothing verifies the signal
/// again, so the bridge's own record is the replay protection, with or without a cache entry.
/// An empty proof is still accepted for a signal that someone cached beforehand by calling the
/// signal service's `proveSignalReceived` directly.
/// @dev Both chains run `SignalService_ReadingRemoteStorageWithCache`: the cache behaves as in
/// production, and a non-empty proof is accepted if and only if the other chain's signal service
/// really holds the signal. The merkle proof and the checkpoint it is verified against are not
/// exercised here; `Bridge2_signalCacheMerkleProof.t.sol` repeats the central cases against the
/// unmodified `SignalService` with real proofs.
/// @dev Messages go from Ethereum to Taiko: `processMessage` runs on the Taiko bridge against the
/// message signal sent on Ethereum, `recallMessage` on the Ethereum bridge against the failure
/// signal sent on Taiko.
contract TestBridge2_signalCache is TestBridge2Base {
    uint256 private constant VALUE = 1 ether;

    /// @dev Any non-empty bytes will do: the fixture reads the remote signal service instead of
    /// decoding them.
    bytes private constant PROOF = hex"01";

    /// @dev No proof at all, which a signal service accepts only for a cached signal.
    bytes private constant EMPTY_PROOF = "";

    /// @dev The slot of `Bridge.messageStatus`, see `Bridge_Layout.sol`.
    uint256 private constant MESSAGE_STATUS_SLOT = 252;

    /// @dev The slot of `Bridge._processedIds`, see `Bridge_Layout.sol`.
    uint256 private constant _PROCESSED_IDS_SLOT = 257;

    SignalService private tSignalService;
    Bridge private taikoBridge;
    SwitchableEtherRecipient private recipient;

    /// @dev Deploys the Taiko bridge and links both signal services through the caching
    /// double.
    function setUpOnTaiko() internal override {
        // Link the two signal services through the caching double, in both directions.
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
                new Bridge(address(resolver), address(tSignalService), address(0), address(0), true)
            )
        );
        vm.deal(address(taikoBridge), 10_000 ether);

        recipient = new SwitchableEtherRecipient();
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    /// @notice A claim with a proof verifies the signal read-only and writes nothing to the
    /// signal service.
    function test_processMessage_NonEmptyProofLeavesSignalServiceUnwritten() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0);
        vm.chainId(taikoChainId);

        // The bridge verifies exactly the message signal the Ethereum bridge sent, and never asks
        // the signal service to cache it.
        vm.expectCall(
            address(tSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (ethereumChainId, address(eBridge), hash, PROOF)
            ),
            1
        );
        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.MessageProcessed(hash, sent, _feelessRelayerStats(PROOF));

        vm.record();
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            taikoBridge.processMessage(sent, PROOF);
        _assertReadButNotWritten(tSignalService);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        _assertMessageDelivered(taikoBridge, sent);
        assertEq(Zachary.balance, VALUE);

        // Nothing was cached: without a proof the signal service still does not know the signal.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        tSignalService.verifySignalReceived(ethereumChainId, address(eBridge), hash, EMPTY_PROOF);
        assertFalse(taikoBridge.isMessageReceived(sent, EMPTY_PROOF));
    }

    /// @notice The storage footprint of a plain claim, Ether to an account without code and no
    /// quota manager: the bridge sets the bit of the message ID in its processed-ID bitmap and
    /// writes nothing else, and the signal service is not written at all. One slot per claim, a
    /// bitmap word that 256 message IDs share, and no status entry for the message.
    function test_processMessage_WritesOnlyTheProcessedIdsWord() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0);
        bytes32 statusSlot = keccak256(abi.encode(hash, MESSAGE_STATUS_SLOT));
        bytes32 wordSlot = _processedIdsWordSlot(sent);
        vm.chainId(taikoChainId);
        assertEq(vm.load(address(taikoBridge), statusSlot), bytes32(0));
        assertEq(vm.load(address(taikoBridge), wordSlot), bytes32(0));

        vm.record();
        vm.prank(Carol);
        taikoBridge.processMessage(sent, PROOF);
        (, bytes32[] memory bridgeWrites) = vm.accesses(address(taikoBridge));
        _assertReadButNotWritten(tSignalService);

        // The exact count is the point: a second bridge write would be a second slot per claim.
        assertEq(bridgeWrites.length, 1, "bridge storage writes");
        assertEq(bridgeWrites[0], wordSlot, "bridge wrote a slot other than the bitmap word");
        assertEq(vm.load(address(taikoBridge), wordSlot), bytes32(uint256(1) << (sent.id & 255)));
        assertEq(vm.load(address(taikoBridge), statusSlot), bytes32(0));
    }

    /// @notice A claim with an empty proof succeeds once the signal was cached through the
    /// signal service directly.
    function test_processMessage_EmptyProofSucceedsWhenSignalCachedBeforehand() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0);
        _cacheMessageSignal(hash);
        vm.chainId(taikoChainId);

        // The cache entry stands in for the proof, and the bridge still only reads.
        vm.expectCall(
            address(tSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (ethereumChainId, address(eBridge), hash, EMPTY_PROOF)
            ),
            1
        );
        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.MessageProcessed(hash, sent, _feelessRelayerStats(EMPTY_PROOF));

        vm.record();
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            taikoBridge.processMessage(sent, EMPTY_PROOF);
        _assertReadButNotWritten(tSignalService);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        _assertMessageDelivered(taikoBridge, sent);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice A claim with an empty proof is rejected while the signal is not cached.
    function test_processMessage_RevertWhen_EmptyProofAndSignalNotCached() public {
        (IBridge.Message memory sent,) = _send(Zachary, 0);

        // Neither a relayer nor the owner gets the message delivered without proving its signal.
        _expectProcessRevert(sent, Carol, EMPTY_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectProcessRevert(sent, Bob, EMPTY_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _assertMessageUnprocessed(taikoBridge, sent);
        assertEq(Zachary.balance, 0);

        // The failed attempts cost the message nothing: it is delivered once a proof is supplied.
        assertTrue(_process(sent, Carol, PROOF) == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice The read-only check still authenticates the message: neither a proof nor the cache
    /// entry of the genuine message vouches for an altered copy of it.
    function test_processMessage_RevertWhen_MessageNotSentOnSource() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0);
        _cacheMessageSignal(hash);

        // Altered: a larger value hashes to a message the Ethereum bridge never sent. Mutated in
        // place and restored, since a memory struct assignment would alias rather than copy.
        sent.value = 2 * VALUE;
        _expectProcessRevert(sent, Carol, PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectProcessRevert(sent, Carol, EMPTY_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        // The altered copy left no status entry and did not take the genuine message's ID.
        _assertMessageUnprocessed(taikoBridge, sent);
        assertEq(Zachary.balance, 0);
        sent.value = VALUE;

        assertTrue(_process(sent, Carol, EMPTY_PROOF) == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice `verifySignalReceived` is unavailable while the signal service is paused. The bridge
    /// reports that as a signal it did not receive, whether a proof or a cache entry would
    /// otherwise vouch for it, and the message stays unprocessed for when the signal service is
    /// back.
    function test_processMessage_RevertWhen_SignalServicePaused() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0);
        _cacheMessageSignal(hash);

        vm.prank(deployer);
        tSignalService.pause();
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        tSignalService.verifySignalReceived(ethereumChainId, address(eBridge), hash, PROOF);

        _expectProcessRevert(sent, Carol, PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectProcessRevert(sent, Carol, EMPTY_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _assertMessageUnprocessed(taikoBridge, sent);
        assertEq(Zachary.balance, 0);

        vm.prank(deployer);
        tSignalService.unpause();

        assertTrue(_process(sent, Carol, PROOF) == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice `ProcessingStats.numCacheOps` stays in the event for ABI compatibility and is always
    /// zero, and no per-cache-operation refund is deducted any more: the relayer is paid for all
    /// of the gas the bridge measured.
    function test_processMessage_ReportsZeroCacheOpsAndChargesFeeOnAllMeasuredGas() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0.01 ether);
        vm.chainId(taikoChainId);

        // A tripwire, not a stand-in: the bridge never calls `proveSignalReceived`, so the cache
        // operations a signal service would report from it can reach neither the stats nor the
        // fee. The verification the bridge does perform stays the real one.
        vm.mockCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            abi.encode(uint256(3))
        );

        // Below the 10 gwei per gas the message offers, so the fee is the mean of the message's
        // price and the base fee for the measured gas, and both terms scale with that gas.
        vm.fee(4 gwei);
        uint256 carolBalance = Carol.balance;

        vm.recordLogs();
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, PROOF);
        Bridge.ProcessingStats memory stats = _processingStats(hash);

        assertTrue(status == IBridge.Status.DONE);
        assertEq(stats.numCacheOps, 0);
        assertEq(stats.proofSize, PROOF.length);
        assertTrue(stats.processedByRelayer);
        assertGt(stats.gasUsedInFeeCalc, taikoBridge.GAS_OVERHEAD());

        uint256 gasCharged = stats.gasUsedInFeeCalc;
        uint256 maxFee = gasCharged * sent.fee / sent.gasLimit;
        uint256 baseFee = gasCharged * block.basefee;
        uint256 expectedFee = (maxFee + baseFee) / 2;
        // Guard the branch this test is about: the mean applies and the cap does not.
        assertLt(baseFee, maxFee);
        assertLt(expectedFee, sent.fee);

        assertEq(Carol.balance - carolBalance, expectedFee);
        assertEq(Bob.balance, sent.fee - expectedFee);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice The signal was not cached and a proof for it still verifies, so the bridge's record
    /// of the message ID alone keeps the message from being delivered twice.
    function test_processMessage_RevertWhen_AlreadyProcessedWithoutCachedSignal() public {
        (IBridge.Message memory sent,) = _send(Zachary, 0);
        assertTrue(_process(sent, Carol, PROOF) == IBridge.Status.DONE);

        assertTrue(_isMessageReceived(sent, PROOF));
        assertFalse(_isMessageReceived(sent, EMPTY_PROOF));

        _assertNotProcessableAgain(sent);
        _assertMessageDelivered(taikoBridge, sent);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice The cache entry outlives the message, so its signal keeps verifying even without a
    /// proof. Again the bridge's record of the message ID alone keeps the message from being
    /// delivered twice.
    function test_processMessage_RevertWhen_AlreadyProcessedWithCachedSignal() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0);
        _cacheMessageSignal(hash);
        assertTrue(_process(sent, Carol, EMPTY_PROOF) == IBridge.Status.DONE);

        assertTrue(_isMessageReceived(sent, PROOF));
        assertTrue(_isMessageReceived(sent, EMPTY_PROOF));

        _assertNotProcessableAgain(sent);
        _assertMessageDelivered(taikoBridge, sent);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice A message parked as RETRIABLE is recorded as well, by its ID and in
    /// `messageStatus`, with its value still in the bridge. It cannot be processed again, and the
    /// retry that delivers it does not consult the signal service: nothing reads the cache entry
    /// that `processMessage` no longer writes.
    function test_retryMessage_DeliversRetriableMessageWithoutCachedSignal() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(address(recipient), 0);
        assertTrue(_process(sent, Carol, PROOF) == IBridge.Status.RETRIABLE);
        assertEq(address(recipient).balance, 0);

        assertFalse(_isMessageReceived(sent, EMPTY_PROOF));
        _assertNotProcessableAgain(sent);
        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);
        assertEq(
            vm.load(address(taikoBridge), _processedIdsWordSlot(sent)),
            bytes32(uint256(1) << (sent.id & 255)),
            "message ID not marked"
        );

        recipient.setRejecting(false);
        vm.chainId(taikoChainId);
        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.verifySignalReceived.selector),
            0
        );
        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.prank(Carol);
        taikoBridge.retryMessage(sent, false);

        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(address(recipient).balance, VALUE);
    }

    // ---------------------------------------------------------------
    // recallMessage
    // ---------------------------------------------------------------

    /// @notice A recall with a proof verifies the failure signal read-only and writes nothing to
    /// the signal service.
    function test_recallMessage_NonEmptyProofLeavesSignalServiceUnwritten() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);

        // The bridge verifies exactly the failure signal the Taiko bridge sent, and never asks the
        // signal service to cache it.
        vm.expectCall(
            address(eSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (taikoChainId, address(taikoBridge), failureSignal, PROOF)
            ),
            1
        );
        vm.expectCall(
            address(eSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RECALLED);

        vm.record();
        _recall(sent, PROOF);
        _assertReadButNotWritten(eSignalService);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);

        // Nothing was cached: without a proof the signal service still does not know the signal.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        eSignalService.verifySignalReceived(
            taikoChainId, address(taikoBridge), failureSignal, EMPTY_PROOF
        );
        assertFalse(eBridge.isMessageFailed(sent, EMPTY_PROOF));
    }

    /// @notice A recall with an empty proof succeeds once the failure signal was cached through
    /// the signal service directly.
    function test_recallMessage_EmptyProofSucceedsWhenSignalCachedBeforehand() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        _cacheFailureSignal(hash);

        // The cache entry stands in for the proof, and the bridge still only reads.
        vm.expectCall(
            address(eSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (taikoChainId, address(taikoBridge), failureSignal, EMPTY_PROOF)
            ),
            1
        );
        vm.expectCall(
            address(eSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RECALLED);

        vm.record();
        _recall(sent, EMPTY_PROOF);
        _assertReadButNotWritten(eSignalService);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
    }

    /// @notice A recall with an empty proof is rejected while the failure signal is not cached.
    function test_recallMessage_RevertWhen_EmptyProofAndSignalNotCached() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();

        _expectRecallRevert(sent, EMPTY_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(Bob.balance, 0);

        // The failed attempt costs the message nothing: it is recalled once a proof is supplied.
        _recall(sent, PROOF);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
    }

    /// @notice Same as for `processMessage`: a paused signal service reads as a failure signal that
    /// was not received, and the message stays NEW, recallable once the signal service is back.
    function test_recallMessage_RevertWhen_SignalServicePaused() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        _cacheFailureSignal(hash);

        vm.prank(deployer);
        eSignalService.pause();
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        eSignalService.verifySignalReceived(
            taikoChainId, address(taikoBridge), failureSignal, PROOF
        );

        _expectRecallRevert(sent, PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _expectRecallRevert(sent, EMPTY_PROOF, Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(Bob.balance, 0);

        vm.prank(deployer);
        eSignalService.unpause();

        _recall(sent, PROOF);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
    }

    /// @notice The failure signal was not cached and a proof for it still verifies, so the message
    /// status alone keeps the value from being refunded twice.
    function test_recallMessage_RevertWhen_AlreadyRecalledWithoutCachedSignal() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        _recall(sent, PROOF);

        assertTrue(eBridge.isMessageFailed(sent, PROOF));
        assertFalse(eBridge.isMessageFailed(sent, EMPTY_PROOF));

        _assertNotRecallableAgain(sent);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
    }

    /// @notice The cache entry outlives the recall, so the failure signal keeps verifying even
    /// without a proof. Again the message status alone keeps the value from being refunded twice.
    function test_recallMessage_RevertWhen_AlreadyRecalledWithCachedSignal() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        _cacheFailureSignal(hash);
        _recall(sent, EMPTY_PROOF);

        assertTrue(eBridge.isMessageFailed(sent, PROOF));
        assertTrue(eBridge.isMessageFailed(sent, EMPTY_PROOF));

        _assertNotRecallableAgain(sent);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev The slot of the bitmap word in which the Taiko bridge marks the ID of `_sent`.
    function _processedIdsWordSlot(IBridge.Message memory _sent) private pure returns (bytes32) {
        bytes32 wordsSlot = keccak256(abi.encode(uint256(_sent.srcChainId), _PROCESSED_IDS_SLOT));
        return keccak256(abi.encode(uint256(_sent.id) >> 8, wordsSlot));
    }

    /// @dev Deploys a caching signal service double that reads `_remote`.
    function _newCachingSignalService(address _remote) private returns (address) {
        return address(
            new SignalService_ReadingRemoteStorageWithCache(address(this), _remote, address(0))
        );
    }

    /// @dev Bob sends 1 ether from Ethereum to `_to` on Taiko, leaving him with no Ether. The
    /// message carries a gas limit, so a relayer may process it as well, and offers it `_fee`.
    function _send(
        address _to,
        uint64 _fee
    )
        private
        returns (IBridge.Message memory sent_, bytes32 hash_)
    {
        IBridge.Message memory message = _l1ToL2Message(Bob, VALUE);
        message.to = _to;
        message.gasLimit = 1_000_000;
        message.fee = _fee;

        vm.deal(Bob, VALUE + _fee);
        vm.prank(Bob);
        (hash_, sent_) = eBridge.sendMessage{ value: VALUE + _fee }(message);
    }

    /// @dev Bob's message fails on Taiko for good: its recipient rejects it and Bob gives up on it,
    /// which makes the Taiko bridge send the failure signal a recall on Ethereum has to verify.
    function _sendAndFailOnTaiko() private returns (IBridge.Message memory sent_, bytes32 hash_) {
        (sent_, hash_) = _send(address(recipient), 0);
        assertTrue(_process(sent_, Carol, PROOF) == IBridge.Status.RETRIABLE);

        vm.chainId(taikoChainId);
        vm.prank(Bob);
        taikoBridge.failMessage(sent_);
        vm.chainId(ethereumChainId);
    }

    /// @dev David caches the message signal on Taiko by proving it to the signal service himself,
    /// which anyone may do. From then on it verifies without a proof.
    function _cacheMessageSignal(bytes32 _hash) private onTaiko {
        vm.prank(David);
        tSignalService.proveSignalReceived(ethereumChainId, address(eBridge), _hash, PROOF);
        tSignalService.verifySignalReceived(ethereumChainId, address(eBridge), _hash, EMPTY_PROOF);
    }

    /// @dev Same as `_cacheMessageSignal`, for the failure signal of a message on Ethereum.
    function _cacheFailureSignal(bytes32 _hash) private {
        bytes32 failureSignal = eBridge.signalForFailedMessage(_hash);
        vm.prank(David);
        eSignalService.proveSignalReceived(taikoChainId, address(taikoBridge), failureSignal, PROOF);
        eSignalService.verifySignalReceived(
            taikoChainId, address(taikoBridge), failureSignal, EMPTY_PROOF
        );
    }

    /// @dev Processes `_sent` on the Taiko bridge as `_by` and returns the resulting status.
    function _process(
        IBridge.Message memory _sent,
        address _by,
        bytes memory _proof
    )
        private
        onTaiko
        returns (IBridge.Status status_)
    {
        vm.prank(_by);
        (status_,) = taikoBridge.processMessage(_sent, _proof);
    }

    /// @dev Expects `processMessage` on the Taiko bridge, called by `_by`, to revert with
    /// `_error`.
    function _expectProcessRevert(
        IBridge.Message memory _sent,
        address _by,
        bytes memory _proof,
        bytes4 _error
    )
        private
        onTaiko
    {
        vm.expectRevert(_error);
        vm.prank(_by);
        taikoBridge.processMessage(_sent, _proof);
    }

    /// @dev Anyone may trigger a recall; the refund goes to the source owner regardless.
    function _recall(IBridge.Message memory _sent, bytes memory _proof) private {
        vm.prank(Carol);
        eBridge.recallMessage(_sent, _proof);
    }

    /// @dev Expects `recallMessage` on the Ethereum bridge to revert with `_error`.
    function _expectRecallRevert(
        IBridge.Message memory _sent,
        bytes memory _proof,
        bytes4 _error
    )
        private
    {
        vm.expectRevert(_error);
        _recall(_sent, _proof);
    }

    /// @dev Returns the Taiko bridge's `isMessageReceived` for `_sent` and `_proof`.
    function _isMessageReceived(
        IBridge.Message memory _sent,
        bytes memory _proof
    )
        private
        onTaiko
        returns (bool)
    {
        return taikoBridge.isMessageReceived(_sent, _proof);
    }

    /// @dev Asserts that neither the owner nor a relayer can process the message again, with or
    /// without a proof, and that the Taiko bridge pays nothing out.
    function _assertNotProcessableAgain(IBridge.Message memory _sent) private {
        uint256 balance = address(taikoBridge).balance;

        address[2] memory callers = [_sent.destOwner, Carol];
        for (uint256 i; i < callers.length; ++i) {
            _expectProcessRevert(_sent, callers[i], PROOF, Bridge.B_INVALID_STATUS.selector);
            _expectProcessRevert(_sent, callers[i], EMPTY_PROOF, Bridge.B_INVALID_STATUS.selector);
        }

        assertEq(address(taikoBridge).balance, balance);
    }

    /// @dev Asserts that the message cannot be recalled again, with or without a proof, and that
    /// Bob keeps exactly the one refund.
    function _assertNotRecallableAgain(IBridge.Message memory _sent) private {
        uint256 balance = address(eBridge).balance;

        _expectRecallRevert(_sent, PROOF, Bridge.B_INVALID_STATUS.selector);
        _expectRecallRevert(_sent, EMPTY_PROOF, Bridge.B_INVALID_STATUS.selector);

        assertEq(address(eBridge).balance, balance);
        assertEq(Bob.balance, VALUE);
    }

    /// @dev Asserts that everything recorded since `vm.record()` consulted `_signalService` without
    /// writing a single one of its storage slots.
    function _assertReadButNotWritten(SignalService _signalService) private {
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(_signalService));
        assertGt(reads.length, 0, "signal service was not consulted");
        assertEq(writes.length, 0, "signal service storage was written");
    }

    /// @dev The stats of a message that carries no fee and is processed by a relayer: no fee is
    /// calculated, so no gas is measured, and nothing is ever cached.
    function _feelessRelayerStats(bytes memory _proof)
        private
        pure
        returns (Bridge.ProcessingStats memory)
    {
        return Bridge.ProcessingStats({
            gasUsedInFeeCalc: 0,
            proofSize: uint32(_proof.length),
            numCacheOps: 0,
            processedByRelayer: true
        });
    }

    /// @dev The stats the Taiko bridge reported for `_hash` in the logs recorded since
    /// `vm.recordLogs()`.
    function _processingStats(bytes32 _hash)
        private
        returns (Bridge.ProcessingStats memory stats_)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(taikoBridge)
                    && logs[i].topics[0] == Bridge.MessageProcessed.selector
                    && logs[i].topics[1] == _hash
            ) {
                (, stats_) = abi.decode(logs[i].data, (IBridge.Message, Bridge.ProcessingStats));
                return stats_;
            }
        }
        revert("MessageProcessed not found");
    }
}
