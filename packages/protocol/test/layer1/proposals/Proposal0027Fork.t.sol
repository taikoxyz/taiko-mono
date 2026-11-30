// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0027Harness } from "./Proposal0027Harness.sol";
import { Test, console2 } from "forge-std/src/Test.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import {
    MessageReceiver_RecordingGasBudget
} from "test/shared/bridge/helpers/MessageReceiver_RecordingGasBudget.sol";

/// @dev A relayer that records the message status it observes while it is paid its fee.
contract Proposal0027StatusReadingRelayer {
    Bridge private immutable _bridge;
    bytes32 private _msgHash;

    /// @dev One more than the status seen, so zero means the payout never arrived.
    uint256 public statusSeenPlusOne;

    constructor(Bridge _bridgeAddress) {
        _bridge = _bridgeAddress;
    }

    function relay(IBridge.Message calldata _message) external {
        _msgHash = _bridge.hashMessage(_message);
        _bridge.processMessage(_message, "");
    }

    receive() external payable {
        statusSeenPlusOne = uint256(_bridge.messageStatus(_msgHash)) + 1;
    }
}

/// @dev A recipient that rejects Ether until it is told to accept it.
contract Proposal0027ToggleReceiver {
    bool public accepting;

    function accept() external {
        accepting = true;
    }

    receive() external payable {
        require(accepting, "rejecting");
    }
}

/// @notice Rehearses the Proposal0027 bridge upgrades against live mainnet state.
/// @dev Skipped unless `L1_FORK_URL` / `L2_FORK_URL` are set, because CI configures no RPC
/// endpoints. Each chain is forked at a pinned block where the new implementation is deployed
/// and the proxy still runs the one Proposal0025 installed, so the rehearsal replays the same
/// state after execution too. The RPCs must serve state at those blocks; for L1 that takes an
/// archive node. Run with:
///
///   L1_FORK_URL=https://mainnet.gateway.tenderly.co L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
///     FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0027ForkTest -vv
///
/// A fork of the wrong chain, or whose bridge does not run the Proposal0025 implementation at the
/// pinned block, fails rather than skips. The L1 batch, and the L2 message it sends, are taken
/// from the committed `Proposal0027.action.md`, which `Proposal0027.t.sol` compares with what
/// `BuildProposal` builds. While the constants in `Proposal0027.s.sol` were placeholders, the
/// implementations were built inside the fork and the batch was the harness's stand-in.
///
/// On each chain the rehearsal first pins what the outgoing implementation does: a relayer can
/// settle a message while handing its recipient about half its invocation budget, and a relayer
/// that is paid its fee still sees the message as `NEW`. It leaves one message `RETRIABLE`. Then it
/// upgrades the bridge the way governance will: on L1 by executing the whole batch as the DAO
/// controller, the `sendMessage` to L2 included; on L2 by delivering the batch through
/// `processMessage`, so the bridge upgrades itself from inside its own frame. Afterwards the same
/// starved relay reverts with `B_INSUFFICIENT_INVOCATION_GAS` and a sufficient one hands over the
/// whole budget, the relayer sees `DONE` while it is paid, Ether still reaches a never-used
/// account without any forwarding headroom, the `RETRIABLE` message is retried to `DONE`, and the
/// bridge keeps sending and serving governance. The signal proofs are mocked on both forks, as in
/// `Proposal0025Fork.t.sol`: a valid proof cannot be synthesised against a fork.
/// @custom:security-contact security@taiko.xyz
contract Proposal0027ForkTest is Test {
    /// @dev One chain's end of the rehearsal.
    struct Side {
        uint64 chainId;
        uint64 peerChainId;
        address bridge;
    }

    /// @dev Live values read before the upgrade, compared against afterwards.
    struct Before {
        uint64 messageId;
        address owner;
        bool paused;
    }

    /// @dev EIP-1967 implementation slot.
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The implementations Proposal0025 installed and this proposal replaces.
    address private constant _P25_BRIDGE_IMPL_L1 = 0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6;
    address private constant _P25_BRIDGE_IMPL_L2 = 0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3;

    /// @dev The forked blocks: after the new implementations were deployed (L1 block 26,525,913,
    /// L2 block 14,685,733) and before the proxies were upgraded.
    uint256 private constant _L1_FORK_BLOCK = 26_526_000;
    uint256 private constant _L2_FORK_BLOCK = 14_687_000;

    /// @dev The invocation budget of the messages relayed to a recording recipient, the gas a
    /// starved relay supplies, and the gas a sufficient one supplies.
    uint32 private constant _INVOCATION_GAS = 1_000_000;
    uint256 private constant _STARVED_RELAY_GAS = 600_000;
    uint256 private constant _SUFFICIENT_RELAY_GAS = 1_500_000;

    /// @dev The id of the next message delivered from the peer chain.
    uint64 private _nextMessageId = 9_270_000;

    function test_l1_upgradesAgainstLiveState() external {
        if (!_fork("L1_FORK_URL", _L1_FORK_BLOCK, 1, L1.BRIDGE, _P25_BRIDGE_IMPL_L1)) return;
        _mockSignalProofs(L1.SIGNAL_SERVICE, 167_000, L2.BRIDGE);
        // Start from a full Ether quota, whatever the fork's recent traffic left.
        vm.warp(block.timestamp + 24 hours);

        Side memory side = _l1Side();
        Proposal0027Harness harness = new Proposal0027Harness();
        address bridgeImpl = _l1BridgeImpl(harness);

        Proposal0027ToggleReceiver retriable = _rehearseBeforeUpgrade(side);
        IBridge.Message memory pending = _leaveRetriable(side, retriable);
        Before memory before = _snapshot(side);

        // Execute the whole L1 batch the way the DAO controller will: the upgrade, then the
        // sendMessage that BuildProposal appends, through the just-upgraded bridge.
        Controller.Action[] memory actions = _l1Batch(harness, bridgeImpl);
        assertEq(actions.length, 2);
        _executeAs(L1.DAO_CONTROLLER, actions);

        Bridge bridge = Bridge(payable(L1.BRIDGE));
        assertEq(_implementationOf(L1.BRIDGE), bridgeImpl);
        _assertL1Immutables(bridge);
        // The governance message left through the new implementation.
        _assertStateKept(side, before, 1);

        _rehearseAfterUpgrade(side, retriable, pending);
    }

    function test_l2_selfUpgradeThroughProcessMessage() external {
        if (!_fork("L2_FORK_URL", _L2_FORK_BLOCK, 167_000, L2.BRIDGE, _P25_BRIDGE_IMPL_L2)) return;
        _rehearseL2Upgrade(L2.PERMISSIONLESS_EXECUTOR);
    }

    /// @dev The same rehearsal driven by a relayer rather than the destination owner: a relayer
    /// receives `_invocationGasLimit` rather than `gasleft()`, which is what this case covers.
    function test_l2_selfUpgradeThroughProcessMessage_byRelayer() external {
        if (!_fork("L2_FORK_URL", _L2_FORK_BLOCK, 167_000, L2.BRIDGE, _P25_BRIDGE_IMPL_L2)) return;
        _rehearseL2Upgrade(makeAddr("relayer"));
    }

    // ---------------------------------------------------------------
    // L2
    // ---------------------------------------------------------------

    /// @dev Runs the L2 rehearsal with `_caller` processing the governance message.
    /// @param _caller The address that calls `processMessage`.
    function _rehearseL2Upgrade(address _caller) private {
        _mockSignalProofs(L2.SIGNAL_SERVICE, 1, L1.BRIDGE);

        Side memory side = _l2Side();
        Proposal0027Harness harness = new Proposal0027Harness();
        address bridgeImpl = _l2BridgeImpl(harness);

        Proposal0027ToggleReceiver retriable = _rehearseBeforeUpgrade(side);
        IBridge.Message memory pending = _leaveRetriable(side, retriable);
        Before memory before = _snapshot(side);

        _executeL2Batch(harness, bridgeImpl, _caller);

        Bridge bridge = Bridge(payable(L2.BRIDGE));
        _assertL2Immutables(bridge);
        _assertStateKept(side, before, 0);

        _rehearseAfterUpgrade(side, retriable, pending);
        _deliverGovernanceMessageThroughUpgradedBridge(_caller);
    }

    /// @dev Delivers the L2 action the way governance will: as a processMessage call on the bridge
    /// itself, which is what exercises the mid-call self-upgrade. The message is the one the
    /// committed L1 batch sends, with the fields the L1 bridge fills in when it sends it.
    /// @param _harness The proposal.
    /// @param _bridgeImpl The implementation the L2 bridge proxy upgrades to.
    /// @param _caller The address that calls `processMessage`.
    function _executeL2Batch(
        Proposal0027Harness _harness,
        address _bridgeImpl,
        address _caller
    )
        private
    {
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        IBridge.Message memory message = _harness.placeholdersPending()
            ? _harness.standInL2Message(_bridgeImpl)
            : _harness.decodeSendMessage(_harness.committedAllActions()[1].data);
        message.id = _nextMessageId++;
        message.from = L1.DAO_CONTROLLER;
        message.srcChainId = 1;

        // On the relayer branch the invocation receives message.gasLimit minus the message's own
        // minimum, not gasleft(). Pin that budget so the 5,000,000 in the proposal is shown to be
        // sufficient rather than assumed: 5,000,000 - (13,312 calldata cost + 800,000 GAS_RESERVE)
        // for this message's 388 bytes of data. `Proposal0027.t.sol` pins the 388.
        if (_caller != message.destOwner) {
            assertEq(
                message.gasLimit - bridge.getMessageMinGasLimit(message.data.length),
                4_186_688,
                "relayer invocation budget moved; re-derive it before trusting this rehearsal"
            );
        }

        vm.prank(_caller);
        (IBridge.Status status, IBridge.StatusReason reason) = bridge.processMessage(message, "");

        // A passing transaction is NOT evidence the upgrade worked: a reverting invocation becomes
        // RETRIABLE without reverting processMessage. Assert the status as well as the slot.
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK));
        assertEq(_implementationOf(L2.BRIDGE), _bridgeImpl);
    }

    /// @dev A later governance message reaches the DelegateController through the upgraded bridge.
    /// @param _caller The address that calls `processMessage`.
    function _deliverGovernanceMessageThroughUpgradedBridge(address _caller) private {
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = Controller.Action({
            target: L2.SHARED_RESOLVER,
            value: 0,
            data: abi.encodeCall(
                DefaultResolver.registerAddress,
                (uint256(167_000), LibNames.B_ERC20_VAULT, L2.ERC20_VAULT)
            )
        });

        IBridge.Message memory message;
        message.id = _nextMessageId++;
        message.from = L1.DAO_CONTROLLER;
        message.srcChainId = 1;
        message.srcOwner = L1.DAO_CONTROLLER;
        message.destChainId = 167_000;
        message.destOwner = L2.PERMISSIONLESS_EXECUTOR;
        message.to = L2.DELEGATE_CONTROLLER;
        message.gasLimit = 5_000_000;
        message.data = abi.encodeCall(
            IMessageInvocable.onMessageInvocation,
            (abi.encodePacked(uint64(0), abi.encode(actions)))
        );

        // The DelegateController only executes after `IBridge(msg.sender).context()` named the DAO
        // controller on chain 1, so this event proves the new implementation served the context.
        vm.expectEmit(true, false, false, true, L2.DELEGATE_CONTROLLER);
        emit Controller.ActionExecuted(actions[0].target, actions[0].value, actions[0].data);
        // Give the Bridge a finite call budget, including room for proof verification and the
        // full invocation budget on the relayer path.
        vm.prank(_caller);
        (IBridge.Status status, IBridge.StatusReason reason) =
            Bridge(payable(L2.BRIDGE)).processMessage{ gas: 6_000_000 }(message, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE), "governance message was not invoked");
        assertEq(
            uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK), "governance action failed"
        );
    }

    // ---------------------------------------------------------------
    // Behaviour before and after the upgrade, on either chain
    // ---------------------------------------------------------------

    /// @dev Pins what the outgoing implementation does, so the rehearsal shows a transition rather
    /// than a state.
    /// @param _side The chain under rehearsal.
    /// @return retriable_ A recipient for the message `_leaveRetriable` parks.
    function _rehearseBeforeUpgrade(Side memory _side)
        private
        returns (Proposal0027ToggleReceiver retriable_)
    {
        // The post-call check passes whenever the recipient returns gas, so a relayer can settle
        // a message while forwarding far less than the budget its sender paid for.
        MessageReceiver_RecordingGasBudget recorder = new MessageReceiver_RecordingGasBudget();
        IBridge.Message memory starved = _callMessage(_side, address(recorder));
        vm.prank(makeAddr("relayer before"));
        (IBridge.Status status,) =
            Bridge(payable(_side.bridge)).processMessage{ gas: _STARVED_RELAY_GAS }(starved, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertLt(recorder.recordedBudget(), _INVOCATION_GAS - 100, "the recipient was not starved");

        // The status is written after the payouts, so a relayer being paid still reads NEW.
        assertEq(_statusSeenByRelayer(_side), uint8(IBridge.Status.NEW));

        retriable_ = new Proposal0027ToggleReceiver();
    }

    /// @dev Parks a message in `RETRIABLE` before the upgrade, to be retried after it.
    /// @param _side The chain under rehearsal.
    /// @param _recipient A recipient that rejects Ether for now.
    /// @return message_ The parked message.
    function _leaveRetriable(
        Side memory _side,
        Proposal0027ToggleReceiver _recipient
    )
        private
        returns (IBridge.Message memory message_)
    {
        message_ = _etherMessage(_side, address(_recipient), 1 ether);
        message_.destOwner = makeAddr("owner of the retriable message");

        vm.prank(message_.destOwner);
        (IBridge.Status status,) = Bridge(payable(_side.bridge)).processMessage(message_, "");
        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
    }

    /// @dev Shows the behaviour the incoming implementation ships and that live state survived.
    /// @param _side The chain under rehearsal.
    /// @param _retriable The recipient of the message parked before the upgrade.
    /// @param _pending The message parked before the upgrade.
    function _rehearseAfterUpgrade(
        Side memory _side,
        Proposal0027ToggleReceiver _retriable,
        IBridge.Message memory _pending
    )
        private
    {
        Bridge bridge = Bridge(payable(_side.bridge));

        // The same starved relay now reverts before the recipient is called...
        MessageReceiver_RecordingGasBudget recorder = new MessageReceiver_RecordingGasBudget();
        IBridge.Message memory message = _callMessage(_side, address(recorder));
        vm.prank(makeAddr("relayer after"));
        vm.expectRevert(Bridge.B_INSUFFICIENT_INVOCATION_GAS.selector);
        bridge.processMessage{ gas: _STARVED_RELAY_GAS }(message, "");

        // ...and a relay with enough gas hands the recipient its whole budget.
        vm.prank(makeAddr("relayer after"));
        (IBridge.Status status,) = bridge.processMessage{ gas: _SUFFICIENT_RELAY_GAS }(message, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertLe(recorder.recordedBudget(), _INVOCATION_GAS);
        // Allow for the opcodes the recipient runs before GAS.
        assertGe(recorder.recordedBudget(), _INVOCATION_GAS - 100);

        // The status is written before the payouts, so a relayer being paid reads DONE.
        assertEq(_statusSeenByRelayer(_side), uint8(IBridge.Status.DONE));

        // A recipient without code needs no forwarding headroom: Ether reaches a never-used
        // account from a relay that supplies less gas than the message's invocation budget.
        address newAccount = makeAddr(string.concat("never used ", vm.toString(_side.chainId)));
        assertEq(newAccount.codehash, bytes32(0));
        IBridge.Message memory firstDeposit = _etherMessage(_side, newAccount, 1 ether);
        firstDeposit.gasLimit = bridge.getMessageMinGasLimit(0) + _INVOCATION_GAS;
        vm.prank(makeAddr("relayer after"));
        (status,) = bridge.processMessage{ gas: _STARVED_RELAY_GAS }(firstDeposit, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(newAccount.balance, 1 ether);

        // The message parked before the upgrade kept its status and can be retried.
        bytes32 pendingHash = bridge.hashMessage(_pending);
        assertEq(uint8(bridge.messageStatus(pendingHash)), uint8(IBridge.Status.RETRIABLE));
        _retriable.accept();
        vm.prank(_pending.destOwner);
        bridge.retryMessage(_pending, false);
        assertEq(uint8(bridge.messageStatus(pendingHash)), uint8(IBridge.Status.DONE));
        assertEq(address(_retriable).balance, _pending.value);
    }

    /// @dev Relays a fee-bearing message through a relayer contract and reports the message
    /// status that contract read while it was paid.
    /// @param _side The chain under rehearsal.
    /// @return The status the relayer observed in its `receive`.
    function _statusSeenByRelayer(Side memory _side) private returns (uint8) {
        Proposal0027StatusReadingRelayer relayer =
            new Proposal0027StatusReadingRelayer(Bridge(payable(_side.bridge)));

        IBridge.Message memory message =
            _etherMessage(_side, makeAddr("recipient of a relayed message"), 0.1 ether);
        message.fee = 0.01 ether;
        relayer.relay(message);

        assertGt(relayer.statusSeenPlusOne(), 0, "the relayer was not paid");
        assertGt(address(relayer).balance, 0);
        return uint8(relayer.statusSeenPlusOne() - 1);
    }

    /// @dev A zero-value message from the peer chain that reaches `_recipient`'s fallback with an
    /// invocation budget of `_INVOCATION_GAS`.
    /// @param _side The chain under rehearsal.
    /// @param _recipient The contract to call.
    /// @return message_ The message.
    function _callMessage(
        Side memory _side,
        address _recipient
    )
        private
        returns (IBridge.Message memory message_)
    {
        message_ = _etherMessage(_side, _recipient, 0);
        // One byte: too short to be read as a selector, so the bridge forwards it as is.
        message_.data = hex"01";
        message_.gasLimit = Bridge(payable(_side.bridge))
                .getMessageMinGasLimit(message_.data.length) + _INVOCATION_GAS;
    }

    /// @dev A message from the peer chain that delivers `_value` to `_recipient`, with the default
    /// gas limit of one gas above the minimum.
    /// @param _side The chain under rehearsal.
    /// @param _recipient The account to pay.
    /// @param _value The Ether to deliver.
    /// @return message_ The message.
    function _etherMessage(
        Side memory _side,
        address _recipient,
        uint256 _value
    )
        private
        returns (IBridge.Message memory message_)
    {
        message_.id = _nextMessageId++;
        message_.from = makeAddr("sender on the peer chain");
        message_.srcChainId = _side.peerChainId;
        message_.srcOwner = message_.from;
        message_.destChainId = _side.chainId;
        message_.destOwner = _recipient;
        message_.to = _recipient;
        message_.value = _value;
        message_.gasLimit = Bridge(payable(_side.bridge)).getMessageMinGasLimit(0) + 1;
    }

    /// @dev Storage survived the swap and the bridge can still send.
    /// @param _side The chain under rehearsal.
    /// @param _before The live values read before the upgrade.
    /// @param _messagesSentSince The messages the upgrade itself sent through the bridge.
    function _assertStateKept(
        Side memory _side,
        Before memory _before,
        uint64 _messagesSentSince
    )
        private
    {
        Bridge bridge = Bridge(payable(_side.bridge));
        assertEq(bridge.nextMessageId(), _before.messageId + _messagesSentSince);
        assertEq(bridge.owner(), _before.owner);
        assertEq(bridge.paused(), _before.paused);

        (bool enabled,) = bridge.isDestChainEnabled(_side.peerChainId);
        assertTrue(enabled);

        // gasLimit must clear getMessageMinGasLimit(0); below it sendMessage reverts
        // B_INVALID_GAS_LIMIT. Deliberately not 0, which would short-circuit that validation.
        IBridge.Message memory outbound;
        outbound.srcChainId = _side.chainId;
        outbound.destChainId = _side.peerChainId;
        outbound.srcOwner = address(this);
        outbound.destOwner = address(this);
        outbound.to = address(this);
        outbound.gasLimit = 1_000_000;
        bridge.sendMessage(outbound);
        assertEq(bridge.nextMessageId(), _before.messageId + _messagesSentSince + 1);
    }

    /// @dev Reads the live values the upgrade must leave alone.
    /// @param _side The chain under rehearsal.
    /// @return The values.
    function _snapshot(Side memory _side) private view returns (Before memory) {
        Bridge bridge = Bridge(payable(_side.bridge));
        return Before({
            messageId: bridge.nextMessageId(), owner: bridge.owner(), paused: bridge.paused()
        });
    }

    function _l1Side() private pure returns (Side memory) {
        return Side({ chainId: 1, peerChainId: 167_000, bridge: L1.BRIDGE });
    }

    function _l2Side() private pure returns (Side memory) {
        return Side({ chainId: 167_000, peerChainId: 1, bridge: L2.BRIDGE });
    }

    // ---------------------------------------------------------------
    // Implementations
    // ---------------------------------------------------------------

    /// @dev The implementation the L1 bridge upgrades to: the proposal's constant once it names a
    /// deployed contract, otherwise one built here the way `DeployProposal0027L1` builds it.
    /// @param _harness The proposal.
    /// @return impl_ The implementation.
    function _l1BridgeImpl(Proposal0027Harness _harness) private returns (address impl_) {
        impl_ = _harness.BRIDGE_NEW_IMPL_L1();
        if (impl_ == address(0)) {
            console2.log("Proposal0027 L1 constant is a placeholder; building the contract");
            impl_ = address(
                new Bridge(
                    L1.SHARED_RESOLVER,
                    L1.SIGNAL_SERVICE,
                    L1.QUOTA_MANAGER,
                    L1.MULTISIG_ADMIN_TAIKO_ETH,
                    false
                )
            );
        }
        assertGt(impl_.code.length, 0, "not deployed");
        _assertL1Immutables(Bridge(payable(impl_)));
    }

    /// @dev The implementation the L2 bridge upgrades to: the proposal's constant once it names a
    /// deployed contract, otherwise one built here the way `DeployProposal0027L2` builds it.
    /// @param _harness The proposal.
    /// @return impl_ The implementation.
    function _l2BridgeImpl(Proposal0027Harness _harness) private returns (address impl_) {
        impl_ = _harness.BRIDGE_NEW_IMPL_L2();
        if (impl_ == address(0)) {
            console2.log("Proposal0027 L2 constant is a placeholder; building the contract");
            impl_ = address(
                new Bridge(L2.SHARED_RESOLVER, L2.SIGNAL_SERVICE, address(0), address(0), false)
            );
        }
        assertGt(impl_.code.length, 0, "not deployed");
        _assertL2Immutables(Bridge(payable(impl_)));
    }

    /// @dev The batch the DAO controller executes on L1: the one committed in
    /// `Proposal0027.action.md` once the constants are filled in, otherwise the harness's stand-in
    /// for it. The L2 leg is rehearsed on the L2 fork, so the stand-in only needs a non-zero L2
    /// address to give the batch its final shape.
    /// @param _harness The proposal.
    /// @param _bridgeImplL1 The implementation the L1 bridge proxy upgrades to.
    /// @return The batch.
    function _l1Batch(
        Proposal0027Harness _harness,
        address _bridgeImplL1
    )
        private
        returns (Controller.Action[] memory)
    {
        if (!_harness.placeholdersPending()) return _harness.committedAllActions();
        return _harness.standInAllActions(_bridgeImplL1, makeAddr("L2 bridge implementation"));
    }

    function _assertL1Immutables(Bridge _bridge) private view {
        assertEq(_bridge.resolver(), L1.SHARED_RESOLVER);
        assertEq(address(_bridge.signalService()), L1.SIGNAL_SERVICE);
        assertEq(address(_bridge.quotaManager()), L1.QUOTA_MANAGER);
        assertEq(_bridge.pauser(), L1.MULTISIG_ADMIN_TAIKO_ETH);
        assertFalse(_bridge.recallEnabled());
    }

    function _assertL2Immutables(Bridge _bridge) private view {
        assertEq(_bridge.resolver(), L2.SHARED_RESOLVER);
        assertEq(address(_bridge.signalService()), L2.SIGNAL_SERVICE);
        assertEq(address(_bridge.quotaManager()), address(0));
        assertEq(_bridge.pauser(), address(0));
        assertFalse(_bridge.recallEnabled());
    }

    // ---------------------------------------------------------------
    // Fork plumbing
    // ---------------------------------------------------------------

    /// @dev Stand in for message proofs while keeping the upgraded Bridge's zero-app control live.
    /// @param _signalService The chain's signal service.
    /// @param _peerChainId The source chain of the messages under rehearsal.
    /// @param _peerBridge The source Bridge that emitted their signals.
    function _mockSignalProofs(
        address _signalService,
        uint64 _peerChainId,
        address _peerBridge
    )
        private
    {
        vm.mockCall(
            _signalService,
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            abi.encode(uint256(0))
        );
        vm.mockCall(
            _signalService,
            abi.encodeWithSelector(
                ISignalService.verifySignalReceived.selector, _peerChainId, _peerBridge
            ),
            ""
        );

        vm.expectRevert(EssentialContract.ZERO_ADDRESS.selector);
        ISignalService(_signalService)
            .verifySignalReceived(_peerChainId, address(0), bytes32(uint256(1)), "");
    }

    /// @dev Executes `_actions` one by one from `_controller`, the way `Controller._executeActions`
    /// does, aborting on the first failure.
    /// @param _controller The controller that executes the batch.
    /// @param _actions The actions.
    function _executeAs(address _controller, Controller.Action[] memory _actions) private {
        for (uint256 i; i < _actions.length; ++i) {
            vm.prank(_controller);
            (bool success,) = _actions[i].target.call{ value: _actions[i].value }(_actions[i].data);
            assertTrue(success, string.concat("action ", vm.toString(i), " reverted"));
        }
    }

    /// @dev Selects a fork of `_envVar` at `_block`, or marks the test skipped when `_envVar` is
    /// unset. Fails unless the fork is chain `_chainId` and its bridge runs `_outgoingImpl`.
    /// @param _envVar Name of the environment variable holding the RPC URL.
    /// @param _block The block to fork at.
    /// @param _chainId The chain the fork must be.
    /// @param _bridge The chain's bridge proxy.
    /// @param _outgoingImpl The implementation this proposal replaces on that chain.
    /// @return forked_ True when a fork was selected and the test should continue.
    function _fork(
        string memory _envVar,
        uint256 _block,
        uint256 _chainId,
        address _bridge,
        address _outgoingImpl
    )
        private
        returns (bool forked_)
    {
        string memory url = vm.envOr(_envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(_envVar, " is not set"));
            return false;
        }
        vm.createSelectFork(url, _block);
        assertEq(block.chainid, _chainId, string.concat(_envVar, " is not the expected chain"));
        assertEq(
            _implementationOf(_bridge),
            _outgoingImpl,
            "the bridge does not run the implementation Proposal0027 replaces"
        );
        return true;
    }

    /// @dev Reads a proxy's EIP-1967 implementation slot.
    /// @param _proxy The proxy to read.
    /// @return impl_ The implementation address it delegates to.
    function _implementationOf(address _proxy) private view returns (address impl_) {
        impl_ = address(uint160(uint256(vm.load(_proxy, _IMPL_SLOT))));
    }
}
