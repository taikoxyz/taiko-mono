// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2MerkleProofBase } from "./TestBridge2MerkleProofBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @dev The bridge checks signals read-only: `processMessage` and `recallMessage` call the signal
/// service's `verifySignalReceived`, never `proveSignalReceived`, so they leave its received-signal
/// cache unwritten. Both move the message out of NEW in the same call and nothing verifies the
/// signal again, so the message status is the replay protection, with or without a cache entry.
/// An empty proof is still accepted for a signal that someone cached beforehand by calling the
/// signal service's `proveSignalReceived` directly.
contract TestBridge2_signalCacheMerkleProof is TestBridge2MerkleProofBase {
    /// @dev The slot of `Bridge.messageStatus`, see `Bridge_Layout.sol`.
    uint256 private constant MESSAGE_STATUS_SLOT = 252;

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    /// @notice A claim with a merkle proof leaves the signal service untouched and writes a single
    /// slot of the bridge: its status entry for the message.
    function test_processMessage_MerkleProofLeavesSignalServiceUnwritten() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        bytes32 statusSlot = keccak256(abi.encode(hash, MESSAGE_STATUS_SLOT));
        // The message carries no fee, so no gas is measured, and nothing is ever cached.
        Bridge.ProcessingStats memory stats;
        stats.proofSize = uint32(proof.length);
        stats.processedByRelayer = true;
        vm.chainId(taikoChainId);

        vm.expectCall(
            address(tSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (ethereumChainId, address(eBridge), hash, proof)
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
        emit Bridge.MessageProcessed(hash, sent, stats);

        vm.record();
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            taikoBridge.processMessage(sent, proof);
        (, bytes32[] memory bridgeWrites) = vm.accesses(address(taikoBridge));
        _assertReadButNotWritten(tSignalService);

        assertEq(bridgeWrites.length, 1, "bridge storage writes");
        assertEq(bridgeWrites[0], statusSlot, "bridge wrote a slot other than the message status");
        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);

        // Nothing was cached: without a proof the signal service still does not know the signal.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        tSignalService.verifySignalReceived(ethereumChainId, address(eBridge), hash, EMPTY_PROOF);
        assertFalse(taikoBridge.isMessageReceived(sent, EMPTY_PROOF));
    }

    /// @notice The production cache path: David proves the signal to the signal service himself,
    /// which caches it, and the message is then claimed without a proof, once. The cached signal
    /// vouches for no other message. The claim does not write the signal service either.
    function test_processMessage_EmptyProofSucceedsWhenSignalCachedBeforehand() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        vm.chainId(taikoChainId);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, EMPTY_PROOF);

        vm.prank(David);
        tSignalService.proveSignalReceived(ethereumChainId, address(eBridge), hash, proof);

        sent.value = 2 * VALUE;
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, EMPTY_PROOF);
        sent.value = VALUE;

        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.MessageProcessed(hash, sent, Bridge.ProcessingStats(0, 0, 0, true));
        vm.record();
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            taikoBridge.processMessage(sent, EMPTY_PROOF);
        _assertReadButNotWritten(tSignalService);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        assertEq(Zachary.balance, VALUE);

        // The signal is still cached; the message status is what rejects a second claim.
        assertTrue(taikoBridge.isMessageReceived(sent, EMPTY_PROOF));
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, EMPTY_PROOF);
    }

    /// @notice The fixture's proofs are not accepted for just anything: one is rejected until the
    /// state root it is taken against has been checkpointed, and never vouches for a message other
    /// than the one whose signal it proves.
    function test_processMessage_RevertWhen_MerkleProofDoesNotVerify() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        (ICheckpointStore.Checkpoint memory checkpoint, bytes memory proof) =
            _prove(eSignalService, _messageSignalSlot(hash));
        vm.chainId(taikoChainId);

        // No checkpoint for the proof's block yet.
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, proof);

        tSignalService.saveCheckpoint(checkpoint);

        // Altered: a larger value hashes to a message the Ethereum bridge never sent. Mutated in
        // place and restored, since a memory struct assignment would alias rather than copy.
        sent.value = 2 * VALUE;
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, proof);
        sent.value = VALUE;
        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(Zachary.balance, 0);

        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, proof);
        assertTrue(status == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice `ProcessingStats.numCacheOps` stays in the event for ABI compatibility and is always
    /// zero, and no per-cache-operation refund is deducted any more: the relayer is paid for all
    /// of the gas the bridge measured.
    function test_processMessage_ReportsZeroCacheOpsAndChargesFeeOnAllMeasuredGas() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary, 0.01 ether);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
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
        (IBridge.Status status,) = taikoBridge.processMessage(sent, proof);
        Bridge.ProcessingStats memory stats = _processingStats(hash);

        assertTrue(status == IBridge.Status.DONE);
        assertEq(stats.numCacheOps, 0);
        assertEq(stats.proofSize, proof.length);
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

    /// @notice A message parked as RETRIABLE has left NEW as well, with its value still in the
    /// bridge. It cannot be processed again, and the retry that delivers it does not consult the
    /// signal service.
    function test_retryMessage_DeliversRetriableMessageWithoutCachedSignal() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(address(rejectingRecipient));
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        vm.chainId(taikoChainId);

        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, proof);
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertEq(address(rejectingRecipient).balance, 0);

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, proof);

        rejectingRecipient.setToFail(false);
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
        assertEq(address(rejectingRecipient).balance, VALUE);
    }

    // ---------------------------------------------------------------
    // recallMessage
    // ---------------------------------------------------------------

    /// @notice A recall with a merkle proof of the failure signal leaves the signal service
    /// untouched.
    function test_recallMessage_MerkleProofLeavesSignalServiceUnwritten() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        bytes memory proof = _checkpointAndProveFailureSignal(hash);

        vm.expectCall(
            address(eSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (taikoChainId, address(taikoBridge), failureSignal, proof)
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
        vm.prank(Carol);
        eBridge.recallMessage(sent, proof);
        _assertReadButNotWritten(eSignalService);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);

        // Nothing was cached: without a proof the signal service still does not know the signal.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        eSignalService.verifySignalReceived(
            taikoChainId, address(taikoBridge), failureSignal, EMPTY_PROOF
        );
        assertFalse(eBridge.isMessageFailed(sent, EMPTY_PROOF));

        // A second recall is rejected for the message status, before the signal is checked.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        eBridge.recallMessage(sent, EMPTY_PROOF);
        assertEq(Bob.balance, VALUE);
    }

    /// @notice The production cache path for a recall: once David has proven the failure signal to
    /// the signal service, the message is recalled without a proof, once and again without a write.
    function test_recallMessage_EmptyProofSucceedsWhenSignalCachedBeforehand() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        bytes memory proof = _checkpointAndProveFailureSignal(hash);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        eBridge.recallMessage(sent, EMPTY_PROOF);

        vm.prank(David);
        eSignalService.proveSignalReceived(taikoChainId, address(taikoBridge), failureSignal, proof);

        vm.expectCall(
            address(eSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RECALLED);
        vm.record();
        vm.prank(Carol);
        eBridge.recallMessage(sent, EMPTY_PROOF);
        _assertReadButNotWritten(eSignalService);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
        assertTrue(eBridge.isMessageFailed(sent, EMPTY_PROOF));

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(Carol);
        eBridge.recallMessage(sent, EMPTY_PROOF);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Asserts that everything recorded since `vm.record()` consulted `_signalService` without
    /// writing a single one of its storage slots.
    function _assertReadButNotWritten(SignalService _signalService) private {
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(_signalService));
        assertGt(reads.length, 0, "signal service was not consulted");
        assertEq(writes.length, 0, "signal service storage was written");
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
