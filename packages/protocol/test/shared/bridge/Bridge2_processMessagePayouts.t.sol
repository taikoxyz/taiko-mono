// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Bridge, IBridge, LibAddress, TestBridge2Base } from "./TestBridge2Base.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";

/// @dev Reports, while it is being paid, what the bridge has recorded for the watched message: the
/// `messageStatus` entry of its hash and whether its ID is marked as processed. A delivered
/// message is recorded by its ID alone, so the status entry on its own would not show whether a
/// payout comes before or after the record.
contract BridgePayoutReceiver {
    Bridge private immutable _bridge;
    bytes32 private _messageHash;
    uint64 private _srcChainId;
    uint64 private _messageId;
    bool private _rejectEther;
    bytes private _retryCall;

    event PaymentReceived(IBridge.Status status, bool processed);
    event RetryAttempted(bool succeeded, bytes result);

    constructor(Bridge _bridgeAddress) {
        _bridge = _bridgeAddress;
    }

    function watch(IBridge.Message calldata _message, bool _reject) external {
        _messageHash = _bridge.hashMessage(_message);
        _srcChainId = _message.srcChainId;
        _messageId = _message.id;
        _rejectEther = _reject;
    }

    function retryOnPayment(IBridge.Message calldata _message) external {
        _retryCall = abi.encodeCall(IBridge.retryMessage, (_message, false));
    }

    receive() external payable {
        if (_rejectEther) revert ETH_REJECTED();
        emit PaymentReceived(
            _bridge.messageStatus(_messageHash), _bridge.isMessageProcessed(_srcChainId, _messageId)
        );
        if (_retryCall.length != 0) {
            (bool succeeded, bytes memory result) = address(_bridge).call(_retryCall);
            emit RetryAttempted(succeeded, result);
        }
    }

    error ETH_REJECTED();
}

/// @dev Records the caller's gas at the quota call, which the bridge makes just before it records
/// the message as processed.
contract GasRecordingQuotaManager {
    function consumeQuota(address, uint256) external {
        assembly {
            tstore(0, gas())
        }
    }

    function recordedGas() external view returns (uint256 gas_) {
        assembly {
            gas_ := tload(0)
        }
    }
}

/// @dev A relayer that processes a message with an exact gas operand and reports, from the same
/// transaction, a warm fresh-slot write cost and the gas recorded at the quota call.
contract FeeMeasuringRelayer {
    uint256 private _slot;

    function measure(
        Bridge _bridge,
        GasRecordingQuotaManager _quotaManager,
        IBridge.Message calldata _message,
        uint256 _gas
    )
        external
        returns (uint256 slotWriteGas_, uint256 quotaCallGas_)
    {
        // Warm the bridge and its paused flag so their access costs stay out of the result.
        _bridge.paused();

        uint256 value = _slot;
        uint256 gasBefore = gasleft();
        _slot = value + 1;
        slotWriteGas_ = gasBefore - gasleft();

        _bridge.processMessage{ gas: _gas }(_message, "");
        quotaCallGas_ = _quotaManager.recordedGas();
    }

    receive() external payable { }
}

contract TestBridge2_processMessagePayouts is TestBridge2Base {
    /// @dev The relayer fee measures gas up to a reading taken after the bridge has recorded the
    /// message as processed. For a delivered message that record is one bit, and it is the first
    /// one in its bitmap word here. The gas between the quota call and that reading must
    /// therefore be about one fresh-slot write.
    /// forge-config: default.isolate = true
    function test_processMessage_feeMeasurementIncludesStatusWrite() public {
        (int256 afterQuotaCall, uint256 slotWriteGas) = _measureGasAfterQuotaCall(false);
        assertApproxEqAbs(afterQuotaCall, int256(slotWriteGas), 5000);
    }

    /// @dev A message left RETRIABLE is recorded twice, by the bit of its ID and by a status entry
    /// for its hash, each in a fresh slot here, and the fee reading comes after both: the gas
    /// between the quota call and that reading must be about two fresh-slot writes.
    /// forge-config: default.isolate = true
    function test_processMessage_feeMeasurementIncludesBothWritesOfRetriableMessage() public {
        (int256 afterQuotaCall, uint256 slotWriteGas) = _measureGasAfterQuotaCall(true);
        assertApproxEqAbs(afterQuotaCall, int256(2 * slotWriteGas), 5000);
    }

    /// @dev Has a relayer process a fee-bearing message and derives, from the stats the bridge
    /// reports, the gas the bridge measured between its quota call and its fee reading.
    /// The bridge runs without a proxy so the gas operand is its exact starting gas.
    /// @param _retriable Whether the message is left RETRIABLE rather than delivered.
    /// @return afterQuotaCall_ The gas measured between the quota call and the fee reading.
    /// @return slotWriteGas_ What a warm fresh-slot write cost the relayer in the same transaction.
    function _measureGasAfterQuotaCall(bool _retriable)
        private
        returns (int256 afterQuotaCall_, uint256 slotWriteGas_)
    {
        GasRecordingQuotaManager quotaManager = new GasRecordingQuotaManager();
        Bridge bridge = new Bridge(
            address(resolver), address(eSignalService), address(quotaManager), address(0), true
        );
        vm.deal(address(bridge), 10 ether);
        FeeMeasuringRelayer relayer = new FeeMeasuringRelayer();

        // A gas limit of one makes the relayer earn the whole fee.
        IBridge.Message memory message = _l2ToL1Message(Alice, 0);
        message.fee = 1 ether;
        message.gasLimit = 1;
        if (_retriable) {
            // Value for an ordinary account is delivered by an invocation, and a gas limit of one
            // leaves the invocation no gas: the message is left RETRIABLE without a call.
            message.to = Zachary;
            message.value = 1;
        } else {
            // The bridge is the target, so the invocation is skipped.
            message.to = address(bridge);
        }

        uint256 processGas = 1_000_000;
        uint256 quotaCallGas;
        vm.recordLogs();
        (slotWriteGas_, quotaCallGas) =
            relayer.measure{ gas: 2_000_000 }(bridge, quotaManager, message, processGas);

        Bridge.ProcessingStats memory stats = _processingStats(address(bridge));
        assertTrue(stats.processedByRelayer);
        assertEq(address(relayer).balance, message.fee);
        assertEq(
            uint256(bridge.messageStatus(bridge.hashMessage(message))),
            uint256(_retriable ? IBridge.Status.RETRIABLE : IBridge.Status.NEW)
        );
        assertTrue(bridge.isMessageProcessed(message.srcChainId, message.id));

        // Remove the fixed allowances to get the gas measured since processMessage started.
        uint256 calldataCost = bridge.getMessageMinGasLimit(0) - bridge.GAS_RESERVE();
        uint256 measured = stats.gasUsedInFeeCalc - bridge.GAS_OVERHEAD() - calldataCost;
        // The quota manager sees 63/64 of the bridge's gas at the call.
        afterQuotaCall_ = int256(quotaCallGas * 64 / 63 + measured) - int256(processGas);
    }

    function _processingStats(address _bridge)
        private
        returns (Bridge.ProcessingStats memory stats_)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == _bridge && logs[i].topics[0] == Bridge.MessageProcessed.selector)
            {
                (, stats_) = abi.decode(logs[i].data, (IBridge.Message, Bridge.ProcessingStats));
                return stats_;
            }
        }
        revert("MessageProcessed not found");
    }

    /// @dev A delivered message is recorded by its ID alone, so both payouts see that mark and
    /// no status entry.
    function test_processMessage_payoutsObserveProcessedIdOfDeliveredMessage() public {
        _assertPayoutSequence(true);
    }

    /// @dev A message left RETRIABLE has its ID marked and a status entry, and both payouts see
    /// both.
    function test_processMessage_payoutsObserveRetriableStatus() public {
        _assertPayoutSequence(false);
    }

    function test_processMessage_RevertWhen_refundFailsAfterInvocationAndRelayerPayout() public {
        BridgePayoutReceiver owner = new BridgePayoutReceiver(eBridge);
        BridgePayoutReceiver relayer = new BridgePayoutReceiver(eBridge);
        BridgePayoutReceiver recipient = new BridgePayoutReceiver(eBridge);

        IBridge.Message memory message = _l2ToL1Message(address(owner), 2 ether);
        message.fee = 5_000_000;
        message.to = address(recipient);
        uint256 bridgeBalance = address(eBridge).balance;

        owner.watch(message, true);
        relayer.watch(message, false);
        recipient.watch(message, false);

        vm.expectCall(address(recipient), message.value, "");
        vm.expectCall(address(relayer), "");
        vm.expectCall(address(owner), "");
        vm.prank(address(relayer));
        vm.expectRevert(LibAddress.ETH_TRANSFER_FAILED.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // The failed refund rolled the claim back, the mark on the message ID included.
        _assertMessageUnprocessed(eBridge, message);
        assertEq(address(recipient).balance, 0);
        assertEq(address(relayer).balance, 0);
        assertEq(address(owner).balance, 0);
        assertEq(address(eBridge).balance, bridgeBalance);

        // The same message can be processed once the refund receiver accepts payment.
        owner.watch(message, false);
        vm.prank(address(relayer));
        eBridge.processMessage(message, FAKE_PROOF);
        _assertMessageDelivered(eBridge, message);
        assertEq(address(recipient).balance, message.value);
        assertGt(address(relayer).balance, 0);
        assertGt(address(owner).balance, 0);
        assertEq(address(relayer).balance + address(owner).balance, message.fee);
    }

    /// @dev Processes a message whose recipient, relayer and owner all report what the bridge has
    /// recorded when they are paid, and asserts the order: the recipient is invoked before the
    /// record exists, the relayer and the owner are paid after it.
    /// @param _invocationSucceeds Whether the recipient accepts the message's value, which
    /// delivers the message, or rejects it, which leaves the message RETRIABLE.
    function _assertPayoutSequence(bool _invocationSucceeds) private {
        // What `processMessage` returns and announces, and the status entry it leaves behind: none
        // for a delivered message.
        IBridge.Status expectedStatus =
            _invocationSucceeds ? IBridge.Status.DONE : IBridge.Status.RETRIABLE;
        IBridge.Status expectedEntry =
            _invocationSucceeds ? IBridge.Status.NEW : IBridge.Status.RETRIABLE;

        BridgePayoutReceiver owner = new BridgePayoutReceiver(eBridge);
        BridgePayoutReceiver relayer = new BridgePayoutReceiver(eBridge);
        BridgePayoutReceiver recipient = new BridgePayoutReceiver(eBridge);

        IBridge.Message memory message = _l2ToL1Message(address(owner), 2 ether);
        message.fee = 5_000_000;
        message.to = address(recipient);
        bytes32 hash = eBridge.hashMessage(message);

        owner.watch(message, false);
        relayer.watch(message, false);
        recipient.watch(message, !_invocationSucceeds);
        if (!_invocationSucceeds) owner.retryOnPayment(message);

        if (_invocationSucceeds) {
            vm.expectEmit(address(recipient));
            emit BridgePayoutReceiver.PaymentReceived(IBridge.Status.NEW, false);
        }
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, expectedStatus);
        vm.expectEmit(address(relayer));
        emit BridgePayoutReceiver.PaymentReceived(expectedEntry, true);
        vm.expectEmit(address(owner));
        emit BridgePayoutReceiver.PaymentReceived(expectedEntry, true);
        if (!_invocationSucceeds) {
            vm.expectEmit(address(owner));
            emit BridgePayoutReceiver.RetryAttempted(
                false, abi.encodeWithSelector(EssentialContract.REENTRANT_CALL.selector)
            );
        }

        vm.prank(address(relayer));
        (IBridge.Status status,) = eBridge.processMessage(message, FAKE_PROOF);

        assertEq(uint256(status), uint256(expectedStatus));
        assertEq(uint256(eBridge.messageStatus(hash)), uint256(expectedEntry));
        assertTrue(eBridge.isMessageProcessed(message.srcChainId, message.id));
        assertEq(address(recipient).balance, _invocationSucceeds ? message.value : 0);
        assertEq(address(relayer).balance + address(owner).balance, message.fee);
    }
}
