// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";
import {
    MessageReceiver_CreatingFreshStorageSlots
} from "test/shared/bridge/helpers/MessageReceiver_CreatingFreshStorageSlots.sol";
import {
    MessageReceiver_RecordingGasBudget
} from "test/shared/bridge/helpers/MessageReceiver_RecordingGasBudget.sol";
import {
    MessageReceiver_SendingHalfEtherBalance
} from "test/shared/bridge/helpers/MessageReceiver_SendingHalfEtherBalance.sol";

contract Target is IMessageInvocable {
    uint256 public receivedEther;
    IBridge private bridge;
    IBridge.Context public ctx;

    constructor(IBridge _bridge) {
        bridge = _bridge;
    }

    function onMessageInvocation(bytes calldata) external payable {
        ctx = bridge.context();
        receivedEther += msg.value;
    }

    function anotherFunc(bytes calldata) external payable {
        receivedEther += msg.value;
    }

    fallback() external payable {
        ctx = bridge.context();
        receivedEther += msg.value;
    }

    receive() external payable { }
}

contract EmptyContract_WithInfiniteFallback {
    fallback() external payable {
        while (true) { } // infinite loop
    }
}

contract TestBridge2_processMessage is TestBridge2Base {
    /// @dev Mirrors Bridge._SEND_ETHER_GAS_LIMIT (135,000, `private`) plus the 2,300 stipend a
    /// value-bearing CALL always adds. Retuning the bridge constant must move this one too.
    /// Written as a literal rather than `135_000 + 2_300` because forge fmt's handling of
    /// underscores inside a constant expression differs between versions.
    uint256 private constant _EXPECTED_SEND_BUDGET = 137_300;

    function test_bridge2_processMessage_basic() public dealEther(Alice) assertSameTotalBalance {
        vm.startPrank(Alice);

        IBridge.Message memory message;

        vm.expectRevert(Bridge.B_INVALID_CHAINID.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        message.destChainId = ethereumChainId;
        vm.expectRevert(Bridge.B_INVALID_CHAINID.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        message.srcChainId = ethereumChainId;
        vm.expectRevert(Bridge.B_INVALID_CHAINID.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        message.srcChainId = taikoChainId + 1;
        vm.expectRevert(Bridge.B_PERMISSION_DENIED.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        message.srcChainId = taikoChainId;
        vm.expectRevert(Bridge.B_PERMISSION_DENIED.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        message.gasLimit = 1_000_000;
        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);

        eBridge.processMessage(message, FAKE_PROOF);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);

        vm.stopPrank();

        vm.prank(deployer);
        resolver.registerAddress(message.srcChainId, "bridge", address(0));

        vm.startPrank(Alice);

        message.id += 1;
        vm.expectRevert(IResolver.RESOLVED_TO_ZERO_ADDRESS.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        vm.stopPrank();
    }

    function test_bridge2_processMessage__special_to_address__0_fee__nonezero_gaslimit()
        public
        transactBy(Carol)
        assertSameTotalBalance
    {
        IBridge.Message memory message = _l2ToL1Message(address(0), 2 ether);
        message.to = address(0);
        vm.expectRevert(LibAddress.ETH_TRANSFER_FAILED.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        message.destOwner = Alice;
        uint256 aliceBalance = Alice.balance;
        eBridge.processMessage(message, FAKE_PROOF);
        assertEq(Alice.balance, aliceBalance + 2 ether);

        message.to = address(eBridge);
        aliceBalance = Alice.balance;
        eBridge.processMessage(message, FAKE_PROOF);
        assertEq(Alice.balance, aliceBalance + 2 ether);

        message.to = address(eSignalService);
        aliceBalance = Alice.balance;
        eBridge.processMessage(message, FAKE_PROOF);
        assertEq(Alice.balance, aliceBalance + 2 ether);

        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
    }

    function test_bridge2_processMessage__special_to_address__nonezero_fee__nonezero_gaslimit()
        public
        transactBy(Alice)
        assertSameTotalBalance
    {
        IBridge.Message memory message = _l2ToL1Message(Bob, 2 ether);
        message.to = address(0);
        message.gasLimit = 1;
        message.fee = 5_000_000;

        uint256 bobBalance = Bob.balance;
        uint256 aliceBalance = Alice.balance;

        eBridge.processMessage(message, FAKE_PROOF);

        assertEq(Bob.balance, bobBalance + 2 ether);
        assertEq(Alice.balance, aliceBalance + 5_000_000);

        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);

        message.gasLimit = 10_000_000;
        bobBalance = Bob.balance;
        aliceBalance = Alice.balance;

        eBridge.processMessage(message, FAKE_PROOF);
        assertTrue(Bob.balance > bobBalance + 2 ether);
        assertTrue(Alice.balance < aliceBalance + 5_000_000);
    }

    /// @dev The owner gets the value and the fee in one payment.
    function test_bridge2_processMessage__special_to_address__nonezero_fee__0_gaslimit() public {
        MessageReceiver_CreatingFreshStorageSlots wallet =
            new MessageReceiver_CreatingFreshStorageSlots(5);
        uint256 bridgeBalance = address(eBridge).balance;

        IBridge.Message memory message = _l2ToL1Message(address(wallet), 2 ether);
        message.to = address(0);
        message.gasLimit = 0;
        message.fee = 5_000_000;

        vm.prank(address(wallet));
        eBridge.processMessage(message, FAKE_PROOF);

        assertEq(wallet.receiveCount(), 1);
        assertEq(address(wallet).balance, 2 ether + 5_000_000);
        assertEq(address(eBridge).balance, bridgeBalance - 2 ether - 5_000_000);

        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
    }

    function test_bridge2_processMessage__eoa_to_address__nonezero_fee__nonezero_gaslimit()
        public
        transactBy(Carol)
        assertSameTotalBalance
    {
        IBridge.Message memory message = _l2ToL1Message(Alice, 2 ether);
        message.fee = 5_000_000;
        message.to = David;

        uint256 aliceBalance = Alice.balance;
        uint256 davidBalance = David.balance;

        eBridge.processMessage(message, FAKE_PROOF);
        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);

        assertEq(David.balance, davidBalance + 2 ether);
        assertTrue(Alice.balance > aliceBalance);
        assertTrue(Alice.balance < aliceBalance + 5_000_000);
    }

    function test_bridge2_processMessage__eoa_to_address__nonezero_fee__0_gaslimit()
        public
        transactBy(Alice)
        assertSameTotalBalance
    {
        IBridge.Message memory message = _l2ToL1Message(Alice, 2 ether);
        message.gasLimit = 0;
        message.fee = 1_000_000;
        message.to = David;

        uint256 davidBalance = David.balance;

        eBridge.processMessage(message, FAKE_PROOF);
        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);

        assertEq(David.balance, davidBalance + 2 ether);
    }

    function test_bridge2_processMessage__special_invocation() public transactBy(Carol) {
        Target target = new Target(eBridge);

        uint256 totalBalance = getBalanceForAccounts() + address(target).balance;
        IBridge.Message memory message = _l2ToL1Message(Alice, 2 ether);
        message.to = address(target);
        message.data = abi.encodeCall(Target.anotherFunc, (""));

        uint256 aliceBalance = Alice.balance;
        eBridge.processMessage(message, FAKE_PROOF);
        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(Alice.balance, aliceBalance + 2 ether);
        assertEq(target.receivedEther(), 0 ether);

        // No context is readable outside a message invocation.
        vm.expectRevert(Bridge.B_INVALID_CONTEXT.selector);
        eBridge.context();

        message.data = "1";
        eBridge.processMessage(message, FAKE_PROOF);
        hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(target.receivedEther(), 2 ether);

        (bytes32 msgHash, address from, uint64 srcChainId) = target.ctx();
        assertEq(msgHash, hash);
        assertEq(from, message.from);
        assertEq(srcChainId, message.srcChainId);

        // The context is cleared as soon as the invocation returns, in the same transaction.
        vm.expectRevert(Bridge.B_INVALID_CONTEXT.selector);
        eBridge.context();

        message.to = Bob;
        message.data = "something else";

        uint256 aliceBalanceBefore = Alice.balance;
        eBridge.processMessage(message, FAKE_PROOF);
        hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        // With EIP-7702, EOAs can have code, so we no longer allow arbitrary function calls
        // to any address (EOA or contract). Value goes to destOwner when invocation is prohibited.
        assertEq(Bob.balance, 0);
        assertEq(Alice.balance, aliceBalanceBefore + 2 ether);

        message.to = address(target);
        message.data = abi.encodeCall(Target.onMessageInvocation, (""));
        eBridge.processMessage(message, FAKE_PROOF);
        hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(target.receivedEther(), 4 ether);

        (msgHash, from, srcChainId) = target.ctx();
        assertEq(msgHash, hash);
        assertEq(from, message.from);
        assertEq(srcChainId, message.srcChainId);

        uint256 totalBalance2 = getBalanceForAccounts() + address(target).balance;
        assertEq(totalBalance2, totalBalance);
    }

    /// @dev Pins the budget the capped Ether send actually forwards. It needs no recalibration at
    /// a repricing fork, because the forwarded allowance is independent of what storage writes
    /// cost.
    function test_bridge2_processMessage__capped_send_forwards_expected_gas_budget()
        public
        transactBy(Carol)
    {
        MessageReceiver_RecordingGasBudget wallet = new MessageReceiver_RecordingGasBudget();

        // The whole value goes through the gas-capped send, so the recorded budget is that send's
        // allowance.
        eBridge.processMessage(_l2ToL1Message(address(wallet), 2 ether), FAKE_PROOF);

        // The allowance can never exceed the cap plus the stipend, and frame entry costs a
        // handful of opcodes below it (57 gas as measured).
        assertLe(wallet.recordedBudget(), _EXPECTED_SEND_BUDGET);
        assertGe(wallet.recordedBudget(), _EXPECTED_SEND_BUDGET - 100);

        // The refund of an unused fee, after an invocation that succeeds, gets the same allowance.
        MessageReceiver_RecordingGasBudget refundWallet = new MessageReceiver_RecordingGasBudget();
        IBridge.Message memory message = _l2ToL1Message(address(refundWallet), 2 ether);
        message.to = David;
        message.fee = 5_000_000;
        eBridge.processMessage(message, FAKE_PROOF);

        assertLe(refundWallet.recordedBudget(), _EXPECTED_SEND_BUDGET);
        assertGe(refundWallet.recordedBudget(), _EXPECTED_SEND_BUDGET - 100);
    }

    /// @dev Self-claim (msg.sender == destOwner) with an invocable `to`: processMessage forwards
    /// raw `gasleft()` to the invocation, a budget large enough for a storage-creating receive.
    /// The refund then goes to a second wallet, so the capped send still carries a first receive.
    /// `gasLimit` is deliberately one above the minimum, so `_invocationGasLimit` would yield 1:
    /// collapsing the ternary to its relayer branch hands the invocation 1 gas plus the 2,300
    /// stipend, which cannot complete a 5+1 receive under the current schedule or under
    /// Glamsterdam pricing. Only the `gasleft()` arm can satisfy this wallet, so that mutation
    /// turns this test red and keeps doing so across the fork — a margin sized against today's
    /// prices would not, because the reservoir would absorb the receive's state charges.
    function test_bridge2_processMessage__self_claim_with_invocation() public {
        MessageReceiver_CreatingFreshStorageSlots invocationWallet =
            new MessageReceiver_CreatingFreshStorageSlots(5);
        MessageReceiver_CreatingFreshStorageSlots refundWallet =
            new MessageReceiver_CreatingFreshStorageSlots(5);

        uint256 bridgeBalance = address(eBridge).balance;

        IBridge.Message memory message = _l2ToL1Message(address(refundWallet), 2 ether);
        message.gasLimit = eBridge.getMessageMinGasLimit(0) + 1;
        message.fee = 5_000_000;
        // Empty data and a plain contract `to`: invocation is permitted, so the gasleft() arm
        // of the invocation-budget ternary is taken.
        message.to = address(invocationWallet);

        vm.prank(address(refundWallet));
        eBridge.processMessage(message, FAKE_PROOF);

        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(invocationWallet.receiveCount(), 1);
        assertEq(refundWallet.receiveCount(), 1);
        assertEq(address(invocationWallet).balance, 2 ether);
        // Self-claim takes no relayer cut, so the entire fee is refunded.
        assertEq(address(refundWallet).balance, 5_000_000);
        assertEq(address(eBridge).balance, bridgeBalance - 2 ether - 5_000_000);
    }

    /// @dev The relayer fee payout is a *separate* capped send from the destOwner refund, and a
    /// relayer may itself be a contract. Every other test here pays the fee to an EOA, where the
    /// 2,300 stipend alone suffices and the cap is therefore unconstrained: setting that send's
    /// gas operand to zero leaves the whole suite green. Keeping `destOwner` an EOA makes the
    /// relayer payout the only leg that needs the budget, so this test pins it specifically.
    function test_bridge2_processMessage__fee_payout_to_storage_creating_relayer() public {
        MessageReceiver_CreatingFreshStorageSlots relayerWallet =
            new MessageReceiver_CreatingFreshStorageSlots(5);

        uint256 aliceBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        IBridge.Message memory message = _l2ToL1Message(Alice, 2 ether);
        message.fee = 5_000_000;

        vm.prank(address(relayerWallet));
        eBridge.processMessage(message, FAKE_PROOF);

        bytes32 hash = eBridge.hashMessage(message);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        // The relayer's cut arrived through the capped send, as a first receive.
        assertEq(relayerWallet.receiveCount(), 1);
        uint256 relayerFee = address(relayerWallet).balance;
        assertTrue(relayerFee > 0);
        // Alice got the value plus the fee the relayer left behind, and nothing leaked.
        assertEq(Alice.balance, aliceBalance + 2 ether + 5_000_000 - relayerFee);
        assertEq(address(eBridge).balance, bridgeBalance - 2 ether - 5_000_000);
    }

    /// @dev The recipient gets the message's data and its value, and may pass the Ether on.
    function test_bridge2_processMessage__recipient_decodes_data_and_forwards_ether() public {
        MessageReceiver_SendingHalfEtherBalance receiver =
            new MessageReceiver_SendingHalfEtherBalance();

        IBridge.Message memory message = _l2ToL1Message(Alice, 20 ether);
        message.to = address(receiver);
        message.data = abi.encodeCall(receiver.onMessageInvocation, abi.encode(Carol));

        vm.prank(Bob);
        eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.DONE);
        assertEq(address(receiver).balance, 10 ether);
        assertEq(Carol.balance, 10 ether);
    }

    /// @dev A recipient that burns all the gas of its invocation leaves the message RETRIABLE.
    function test_bridge2_processMessage__recipient_burning_all_gas_leaves_retriable() public {
        IBridge.Message memory message = _l2ToL1Message(Alice, 1000);
        message.fee = 1000;
        message.to = address(new EmptyContract_WithInfiniteFallback());

        vm.prank(Bob);
        eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.RETRIABLE);
    }

    /// @notice The proof size cap binds relayers only: one byte over RELAYER_MAX_PROOF_BYTES a
    /// relayed claim is rejected while the owner may still claim with that proof, and at exactly
    /// the cap a relayed claim goes through.
    function test_bridge2_processMessage_RevertWhen_relayer_proof_too_large() public {
        IBridge.Message memory message = _l2ToL1Message(Alice, 0);
        bytes32 hash = eBridge.hashMessage(message);

        uint256 cap = eBridge.RELAYER_MAX_PROOF_BYTES();

        vm.expectRevert(Bridge.B_PROOF_TOO_LARGE.selector);
        vm.prank(Carol);
        eBridge.processMessage(message, new bytes(cap + 1));
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);

        vm.prank(Alice);
        eBridge.processMessage(message, new bytes(cap + 1));
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);

        message.id += 1;
        hash = eBridge.hashMessage(message);
        vm.prank(Carol);
        eBridge.processMessage(message, new bytes(cap));
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
    }
}
