// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0027Harness } from "./Proposal0027Harness.sol";
import { Proposal0030DHarness } from "./Proposal0030DHarness.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test, console2 } from "forge-std/src/Test.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { QuotaManager } from "src/shared/bridge/QuotaManager.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";

/// @dev A recipient whose delivery always fails, so a message to it parks in `RETRIABLE`.
contract Proposal0030DRejectingReceiver {
    receive() external payable {
        revert("rejecting");
    }
}

/// @notice Rehearses Proposal0030D against live mainnet state; never broadcasts.
/// @dev Skipped unless `L1_FORK_URL` / `L2_FORK_URL` are set, because CI configures no RPC
/// endpoints. Each chain is forked at its latest block. Run with:
///
///   L1_FORK_URL=<l1 rpc> L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
///     FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0030DForkTest -vv
///
/// Proposal0030D must execute after Proposal0027. Where the fork's bridge still runs the
/// implementation Proposal0025 installed, the rehearsal first executes Proposal0027 from its
/// committed action file, so it always replays that order. While the constants in
/// `Proposal0030D.s.sol` are placeholders, the implementations are built inside the fork the way
/// `DeployProposal0030DL1` / `DeployProposal0030DL2` build them, and the batch is the harness's
/// stand-in; once they name deployed contracts, those and the committed action file are used.
///
/// Both chains first show why Part D upgrades the bridges: after the upgrade, a relayed delivery
/// that fails while its recipient vault reports a held reentrancy lock reverts with
/// `B_RECIPIENT_LOCKED` (taikoxyz/taiko-mono#22482), and ordinary failures are still recorded.
///
/// The implementations also carry `recallEnabled = true`, which the remaining tests cover.
/// L1 shows the destination half of a cancelled L2 to L1 withdrawal and the quota around it:
/// `failMessage` and a failing final `retryMessage` revert before the upgrade and mark the message
/// `FAILED` after it, sending the failure signal, without moving the quota or the custody; a token
/// withdrawal over the remaining quota parks in `RETRIABLE` and can now be cancelled; a recall of
/// an L1 to L2 deposit refunds it without debiting the quota; and a delivery still debits it.
/// L2 shows the source half: `recallMessage` reverts before the upgrade and refunds Ether and
/// re-mints bridged tokens after it. The signal proofs are mocked on both forks, as in
/// `Proposal0027Fork.t.sol`: a valid proof cannot be synthesised against a fork.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030DForkTest is Test {
    /// @dev EIP-1967 implementation slot.
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The implementations Proposal0025 installed.
    address private constant _P25_BRIDGE_IMPL_L1 = 0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6;
    address private constant _P25_BRIDGE_IMPL_L2 = 0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3;

    /// @dev The implementations Proposal0027 installs, which this proposal replaces.
    address private constant _P27_BRIDGE_IMPL_L1 = 0x56438dC221456De95fBFAe0161AADF0384690882;
    address private constant _P27_BRIDGE_IMPL_L2 = 0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64;

    /// @dev Bridged WETH on Taiko, minted by the L2 ERC20 vault for L1 WETH deposits.
    address private constant _L2_BRIDGED_WETH = 0x0038cbAC16db1E2EA27f976784235090d9751CD4;

    /// @dev The id of the next message delivered from the peer chain.
    uint64 private _nextMessageId = 9_300_000;

    // ---------------------------------------------------------------
    // L1
    // ---------------------------------------------------------------

    /// @notice Why Part D upgrades the bridges: the new implementation carries the vault-lock check
    /// of taikoxyz/taiko-mono#22482. A relayed delivery to a token vault that fails while the vault
    /// reports that it is inside one of its non-reentrant functions reverts with
    /// `B_RECIPIENT_LOCKED` and leaves the message `NEW`, where Proposal0027's implementation
    /// records it `RETRIABLE` and pays the relayer. Ordinary failures are still recorded. The
    /// vaults' lock is mocked: a fork test cannot hold a vault's transient lock across calls.
    function test_l1_upgradeRejectsRelayedDeliveryToALockedVault() external {
        if (!_forkL1(true)) return;
        Bridge bridge = Bridge(payable(L1.BRIDGE));
        address[3] memory vaults = [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT];
        _assertResolverNamesTheVaults(L1.SHARED_RESOLVER, 1, vaults);

        // Before: Proposal0027's implementation never asks the vault.
        for (uint256 i; i < vaults.length; ++i) {
            _relayToVault(bridge, vaults[i], true, IBridge.Status.RETRIABLE);
        }

        _upgradeL1();

        // After: the failure is not recorded and nobody is paid.
        for (uint256 i; i < vaults.length; ++i) {
            _relayToVault(bridge, vaults[i], true, IBridge.Status.NEW);
        }

        // Each live vault, answering for itself, is not locked, so ordinary failures are recorded.
        vm.clearMockedCalls();
        _mockSignalProofs(L1.SIGNAL_SERVICE, 167_000, L2.BRIDGE);
        for (uint256 i; i < vaults.length; ++i) {
            _relayToVault(bridge, vaults[i], false, IBridge.Status.RETRIABLE);
        }
    }

    /// @notice The upgrade turns on the destination half of a cancellation on Ethereum, and
    /// failing a message moves neither the Ether quota nor the bridge's balance.
    function test_l1_upgradeEnablesFailingAWithdrawal() external {
        if (!_forkL1(true)) return;
        Bridge bridge = Bridge(payable(L1.BRIDGE));

        IBridge.Message memory withdrawal = _parkedL2ToL1EtherWithdrawal();

        // Before: no message can be failed.
        vm.prank(withdrawal.destOwner);
        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        bridge.failMessage(withdrawal);
        vm.prank(withdrawal.destOwner);
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        bridge.retryMessage(withdrawal, true);

        uint64 nextMessageId = bridge.nextMessageId();
        address owner = bridge.owner();
        bool paused = bridge.paused();

        address impl = _upgradeL1();

        assertEq(_implementationOf(L1.BRIDGE), impl);
        _assertL1Addresses(bridge);
        assertTrue(bridge.recallEnabled());
        // The governance message left through the new implementation.
        assertEq(bridge.nextMessageId(), nextMessageId + 1);
        assertEq(bridge.owner(), owner);
        assertEq(bridge.paused(), paused);

        // After: the owner fails the parked withdrawal. Nothing leaves the bridge and no quota is
        // consumed; the failure signal is what the L2 recall proves.
        uint256 quotaBefore = _quota(address(0));
        uint256 balanceBefore = L1.BRIDGE.balance;
        bytes32 msgHash = bridge.hashMessage(withdrawal);

        vm.prank(withdrawal.destOwner);
        bridge.failMessage(withdrawal);

        assertEq(uint8(bridge.messageStatus(msgHash)), uint8(IBridge.Status.FAILED));
        assertTrue(
            ISignalService(L1.SIGNAL_SERVICE)
                .isSignalSent(L1.BRIDGE, bridge.signalForFailedMessage(msgHash))
        );
        assertEq(_quota(address(0)), quotaBefore, "failing a message consumed Ether quota");
        assertEq(L1.BRIDGE.balance, balanceBefore);

        // A FAILED message can be neither retried nor failed again.
        vm.prank(withdrawal.destOwner);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        bridge.retryMessage(withdrawal, false);

        // Deliveries are accounted as before: an Ether delivery debits its value.
        IBridge.Message memory delivery = _etherFromL2(makeAddr("recipient on L1"), 1 ether);
        vm.prank(delivery.destOwner);
        (IBridge.Status status,) = bridge.processMessage(delivery, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(_quota(address(0)), quotaBefore - 1 ether, "a delivery must debit the quota");

        _assertStillSends(bridge, 167_000);
    }

    /// @notice A token withdrawal larger than the remaining quota parks in `RETRIABLE`, consuming
    /// nothing, and the final retry now fails it so that it can be recalled on Taiko.
    function test_l1_overQuotaWithdrawalCanBeCancelled() external {
        if (!_forkL1(true)) return;
        _upgradeL1();
        Bridge bridge = Bridge(payable(L1.BRIDGE));

        uint256 available = _quota(L1.TAIKO_TOKEN);
        uint256 amount = available + 1;
        uint256 custody = IERC20(L1.TAIKO_TOKEN).balanceOf(L1.ERC20_VAULT);
        // The vault holds enough, so only the quota stands in the way.
        assertGe(custody, amount, "vault custody too small for this rehearsal");

        address recipient = makeAddr("TAIKO recipient on L1");
        IBridge.Message memory withdrawal = _taikoWithdrawalFromL2(recipient, amount);

        vm.prank(withdrawal.destOwner);
        (IBridge.Status status,) = bridge.processMessage(withdrawal, "");
        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE), "QM_OUT_OF_QUOTA in the vault");
        assertEq(_quota(L1.TAIKO_TOKEN), available, "a failed delivery consumed token quota");
        assertEq(IERC20(L1.TAIKO_TOKEN).balanceOf(recipient), 0);

        // The final retry fails the same way and marks the message FAILED instead of reverting.
        bytes32 msgHash = bridge.hashMessage(withdrawal);
        vm.prank(withdrawal.destOwner);
        bridge.retryMessage(withdrawal, true);

        assertEq(uint8(bridge.messageStatus(msgHash)), uint8(IBridge.Status.FAILED));
        assertTrue(
            ISignalService(L1.SIGNAL_SERVICE)
                .isSignalSent(L1.BRIDGE, bridge.signalForFailedMessage(msgHash))
        );
        assertEq(_quota(L1.TAIKO_TOKEN), available);
        assertEq(IERC20(L1.TAIKO_TOKEN).balanceOf(L1.ERC20_VAULT), custody);
    }

    /// @notice With both bridges enabled, an Ethereum deposit that fails on Taiko is recalled on
    /// Ethereum. The refund returns what the deposit locked and debits no quota: this is the
    /// path a forged failure proof would use, so the quota does not bound it.
    function test_l1_recallRefundsADepositWithoutDebitingTheQuota() external {
        if (!_forkL1(true)) return;
        _upgradeL1();
        Bridge bridge = Bridge(payable(L1.BRIDGE));
        ERC20Vault vault = ERC20Vault(L1.ERC20_VAULT);
        address depositor = makeAddr("depositor on L1");

        // An Ether deposit and a WETH deposit, sent the way users send them.
        vm.deal(depositor, 1 ether);
        IBridge.Message memory etherDeposit;
        etherDeposit.destChainId = 167_000;
        etherDeposit.srcOwner = depositor;
        etherDeposit.destOwner = depositor;
        etherDeposit.to = depositor;
        etherDeposit.value = 1 ether;
        etherDeposit.gasLimit = 1_000_000;
        vm.prank(depositor);
        (, etherDeposit) = bridge.sendMessage{ value: 1 ether }(etherDeposit);

        deal(L1.WETH_TOKEN, depositor, 1 ether);
        vm.startPrank(depositor);
        IERC20(L1.WETH_TOKEN).approve(address(vault), 1 ether);
        IBridge.Message memory wethDeposit = vault.sendToken(
            ERC20Vault.BridgeTransferOp({
                destChainId: 167_000,
                destOwner: depositor,
                to: depositor,
                fee: 0,
                token: L1.WETH_TOKEN,
                gasLimit: 1_000_000,
                amount: 1 ether
            })
        );
        vm.stopPrank();
        assertEq(depositor.balance, 0);
        assertEq(IERC20(L1.WETH_TOKEN).balanceOf(depositor), 0);

        uint256 etherQuota = _quota(address(0));
        uint256 wethQuota = _quota(L1.WETH_TOKEN);

        // Anyone can recall once the failure on Taiko is proven (mocked here).
        _recall(bridge, etherDeposit);
        _recall(bridge, wethDeposit);
        assertEq(depositor.balance, 1 ether);
        assertEq(IERC20(L1.WETH_TOKEN).balanceOf(depositor), 1 ether);
        assertEq(_quota(address(0)), etherQuota, "a recall debited the Ether quota");
        assertEq(_quota(L1.WETH_TOKEN), wethQuota, "a recall debited the WETH quota");

        // A recalled message cannot be recalled twice.
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        bridge.recallMessage(etherDeposit, "");
    }

    /// @notice Proposal0027's implementation predates the vault-lock check and carries
    /// `recallEnabled = false`, so executing Proposal0027 after Proposal0030D undoes both. Skipped
    /// once Proposal0027 has executed on Ethereum, when that order is no longer possible.
    function test_l1_proposal0027AfterPartD_turnsRecallsOffAgain() external {
        if (!_forkL1(false)) return;
        if (_implementationOf(L1.BRIDGE) != _P25_BRIDGE_IMPL_L1) {
            vm.skip(true, "Proposal0027 has executed on Ethereum");
            return;
        }
        _mockSignalProofs(L1.SIGNAL_SERVICE, 167_000, L2.BRIDGE);
        _upgradeL1();
        Bridge bridge = Bridge(payable(L1.BRIDGE));
        assertTrue(bridge.recallEnabled());

        _executeAs(L1.DAO_CONTROLLER, new Proposal0027Harness().committedAllActions());
        assertEq(_implementationOf(L1.BRIDGE), _P27_BRIDGE_IMPL_L1);
        assertFalse(bridge.recallEnabled(), "Proposal0027 after Part D disables recalls");
    }

    // ---------------------------------------------------------------
    // L2
    // ---------------------------------------------------------------

    /// @notice The same check on Taiko, after the governance message upgrades the bridge.
    function test_l2_upgradeRejectsRelayedDeliveryToALockedVault() external {
        if (!_forkL2()) return;
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        address[3] memory vaults = [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT];
        _assertResolverNamesTheVaults(L2.SHARED_RESOLVER, 167_000, vaults);

        for (uint256 i; i < vaults.length; ++i) {
            _relayToVault(bridge, vaults[i], true, IBridge.Status.RETRIABLE);
        }

        Proposal0030DHarness harness = new Proposal0030DHarness();
        _deliverL2Batch(harness, _l2BridgeImpl(harness), L2.PERMISSIONLESS_EXECUTOR);

        for (uint256 i; i < vaults.length; ++i) {
            _relayToVault(bridge, vaults[i], true, IBridge.Status.NEW);
        }

        vm.clearMockedCalls();
        _mockSignalProofs(L2.SIGNAL_SERVICE, 1, L1.BRIDGE);
        for (uint256 i; i < vaults.length; ++i) {
            _relayToVault(bridge, vaults[i], false, IBridge.Status.RETRIABLE);
        }
    }

    /// @notice The governance message upgrades the Taiko bridge from inside its own frame, then a
    /// withdrawal failed on Ethereum is recalled on Taiko: Ether is refunded and bridged tokens
    /// are minted back.
    function test_l2_upgradeEnablesRecallingAWithdrawal() external {
        if (!_forkL2()) return;
        _rehearseL2(L2.PERMISSIONLESS_EXECUTOR);
    }

    /// @dev The same rehearsal with a relayer delivering the governance message: a relayer
    /// receives the message's invocation budget rather than `gasleft()`.
    function test_l2_upgradeEnablesRecallingAWithdrawal_byRelayer() external {
        if (!_forkL2()) return;
        _rehearseL2(makeAddr("relayer"));
    }

    /// @dev Runs the L2 rehearsal with `_caller` processing the governance message.
    /// @param _caller The address that calls `processMessage`.
    function _rehearseL2(address _caller) private {
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        address withdrawer = makeAddr("withdrawer on L2");

        // Two withdrawals to Ethereum, sent the way users send them: Ether through the bridge and
        // bridged WETH through the vault, which burns it.
        IBridge.Message memory etherWithdrawal = _sendEtherFromL2(withdrawer, 1 ether);
        uint256 supplyBefore = IERC20(_L2_BRIDGED_WETH).totalSupply();
        IBridge.Message memory wethWithdrawal = _sendBridgedWethFromL2(withdrawer, 1 ether);
        assertEq(IERC20(_L2_BRIDGED_WETH).totalSupply(), supplyBefore - 1 ether);

        // Before: no message can be recalled.
        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        bridge.recallMessage(etherWithdrawal, "");

        uint64 nextMessageId = bridge.nextMessageId();
        address owner = bridge.owner();
        bool paused = bridge.paused();

        Proposal0030DHarness harness = new Proposal0030DHarness();
        address impl = _l2BridgeImpl(harness);
        _deliverL2Batch(harness, impl, _caller);

        _assertL2Addresses(bridge);
        assertTrue(bridge.recallEnabled());
        assertEq(bridge.nextMessageId(), nextMessageId);
        assertEq(bridge.owner(), owner);
        assertEq(bridge.paused(), paused);

        // After: both withdrawals are recalled once their failure on Ethereum is proven (mocked).
        _recall(bridge, etherWithdrawal);
        _recall(bridge, wethWithdrawal);
        assertEq(withdrawer.balance, 1 ether);
        assertEq(IERC20(_L2_BRIDGED_WETH).balanceOf(withdrawer), 1 ether);
        assertEq(IERC20(_L2_BRIDGED_WETH).totalSupply(), supplyBefore);

        _failAnL1DepositOnL2(bridge);
        _assertStillSends(bridge, 1);
        _deliverGovernanceMessageThroughUpgradedBridge(_caller);
    }

    /// @dev Recalls `_message` on `_bridge` and checks it ended `RECALLED`.
    function _recall(Bridge _bridge, IBridge.Message memory _message) private {
        _bridge.recallMessage(_message, "");
        assertEq(
            uint8(_bridge.messageStatus(_bridge.hashMessage(_message))),
            uint8(IBridge.Status.RECALLED)
        );
    }

    /// @dev The other direction is enabled too: an Ethereum deposit that fails on Taiko can be
    /// failed there, for a recall on Ethereum.
    function _failAnL1DepositOnL2(Bridge _bridge) private {
        Proposal0030DRejectingReceiver receiver = new Proposal0030DRejectingReceiver();
        IBridge.Message memory deposit = _etherFromL1(address(receiver), 1 ether);
        deposit.destOwner = makeAddr("owner of a deposit on L2");
        vm.prank(deposit.destOwner);
        (IBridge.Status status,) = _bridge.processMessage(deposit, "");
        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));

        vm.prank(deposit.destOwner);
        _bridge.failMessage(deposit);
        bytes32 depositHash = _bridge.hashMessage(deposit);
        assertEq(uint8(_bridge.messageStatus(depositHash)), uint8(IBridge.Status.FAILED));
        assertTrue(
            ISignalService(L2.SIGNAL_SERVICE)
                .isSignalSent(L2.BRIDGE, _bridge.signalForFailedMessage(depositHash))
        );
    }

    /// @dev Delivers the L2 action the way governance will: as a processMessage call on the bridge
    /// itself, which exercises the mid-call self-upgrade.
    /// @param _harness The proposal.
    /// @param _bridgeImpl The implementation the L2 bridge proxy upgrades to.
    /// @param _caller The address that calls `processMessage`.
    function _deliverL2Batch(
        Proposal0030DHarness _harness,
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
        // minimum: 5,000,000 - (13,312 calldata cost + 800,000 GAS_RESERVE) for 388 bytes of data.
        // `Proposal0030D.t.sol` pins the 388.
        if (_caller != message.destOwner) {
            assertEq(
                message.gasLimit - bridge.getMessageMinGasLimit(message.data.length),
                4_186_688,
                "relayer invocation budget moved; re-derive it before trusting this rehearsal"
            );
        }

        vm.prank(_caller);
        (IBridge.Status status, IBridge.StatusReason reason) = bridge.processMessage(message, "");

        // A reverting invocation becomes RETRIABLE without reverting processMessage.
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

        vm.expectEmit(true, false, false, true, L2.DELEGATE_CONTROLLER);
        emit Controller.ActionExecuted(actions[0].target, actions[0].value, actions[0].data);
        vm.prank(_caller);
        (IBridge.Status status, IBridge.StatusReason reason) =
            Bridge(payable(L2.BRIDGE)).processMessage{ gas: 6_000_000 }(message, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE), "governance message was not invoked");
        assertEq(
            uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK), "governance action failed"
        );
    }

    // ---------------------------------------------------------------
    // Messages
    // ---------------------------------------------------------------

    /// @dev A relayer delivers to `_vault` a message the vault rejects for an ordinary reason, and
    /// the outcome is checked: `RETRIABLE` with the relayer paid, or, for `Status.NEW`, a revert
    /// with `B_RECIPIENT_LOCKED` that records nothing and pays nobody.
    /// @param _bridge The bridge on the forked chain.
    /// @param _vault The recipient, one of the chain's token vaults.
    /// @param _locked Whether the vault is mocked to report that its reentrancy lock is held.
    /// Otherwise the vault answers for itself.
    /// @param _expected The status the message must be left in.
    function _relayToVault(
        Bridge _bridge,
        address _vault,
        bool _locked,
        IBridge.Status _expected
    )
        private
    {
        if (_locked) {
            vm.mockCall(
                _vault, abi.encodeCall(EssentialContract.inNonReentrant, ()), abi.encode(true)
            );
        }
        IBridge.Message memory message = _messageTheVaultRejects(_vault);
        address relayer = makeAddr(string.concat("relayer of message ", vm.toString(message.id)));

        vm.prank(relayer);
        if (_expected == IBridge.Status.NEW) {
            vm.expectRevert(Bridge.B_RECIPIENT_LOCKED.selector);
            _bridge.processMessage(message, "");
            assertEq(relayer.balance, 0, "a relayer was paid for a locked vault");
        } else {
            (IBridge.Status status, IBridge.StatusReason reason) =
                _bridge.processMessage(message, "");
            assertEq(uint8(status), uint8(_expected));
            assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_FAILED));
            assertGt(relayer.balance, 0, "the relayer was not paid");
        }
        assertEq(uint8(_bridge.messageStatus(_bridge.hashMessage(message))), uint8(_expected));
    }

    /// @dev A message to `_vault` on the forked chain that every vault rejects for an ordinary
    /// reason: its payload does not decode. It carries a fee, so a relayer is paid whenever the
    /// bridge records the failure.
    /// @param _vault The recipient.
    /// @return message_ The message.
    function _messageTheVaultRejects(address _vault)
        private
        returns (IBridge.Message memory message_)
    {
        message_.id = _nextMessageId++;
        message_.from = makeAddr("sender on the peer chain");
        message_.srcChainId = block.chainid == 1 ? 167_000 : 1;
        message_.srcOwner = message_.from;
        message_.destChainId = uint64(block.chainid);
        message_.destOwner = makeAddr("owner of a message to a vault");
        message_.to = _vault;
        message_.fee = 0.01 ether;
        message_.gasLimit = 1_000_000;
        message_.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, (""));
    }

    /// @dev An L2 to L1 Ether withdrawal whose delivery failed, left `RETRIABLE` on L1.
    /// @return message_ The parked message.
    function _parkedL2ToL1EtherWithdrawal() private returns (IBridge.Message memory message_) {
        Proposal0030DRejectingReceiver receiver = new Proposal0030DRejectingReceiver();
        message_ = _etherFromL2(address(receiver), 1 ether);
        message_.destOwner = makeAddr("owner of a withdrawal on L1");

        vm.prank(message_.destOwner);
        (IBridge.Status status,) = Bridge(payable(L1.BRIDGE)).processMessage(message_, "");
        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
    }

    /// @dev An L2 to L1 TAIKO withdrawal through the vaults, as the L2 vault would have sent it.
    /// @param _to The recipient on L1.
    /// @param _amount The amount withdrawn.
    /// @return message_ The message.
    function _taikoWithdrawalFromL2(
        address _to,
        uint256 _amount
    )
        private
        returns (IBridge.Message memory message_)
    {
        ERC20Vault.CanonicalERC20 memory ctoken = ERC20Vault.CanonicalERC20({
            chainId: 1, addr: L1.TAIKO_TOKEN, decimals: 18, symbol: "TAIKO", name: "Taiko Token"
        });
        message_.id = _nextMessageId++;
        message_.from = L2.ERC20_VAULT;
        message_.srcChainId = 167_000;
        message_.srcOwner = makeAddr("TAIKO withdrawer on L2");
        message_.destChainId = 1;
        message_.destOwner = makeAddr("owner of a TAIKO withdrawal on L1");
        message_.to = L1.ERC20_VAULT;
        message_.gasLimit = 1_000_000;
        message_.data = abi.encodeCall(
            IMessageInvocable.onMessageInvocation,
            (abi.encode(ctoken, message_.srcOwner, _to, _amount))
        );
    }

    /// @dev Sends Ether from L2 to L1 through the bridge, as a user would.
    /// @param _from The sender, also the owner on both chains.
    /// @param _value The Ether sent.
    /// @return message_ The message as sent.
    function _sendEtherFromL2(
        address _from,
        uint256 _value
    )
        private
        returns (IBridge.Message memory message_)
    {
        vm.deal(_from, _value);
        message_.destChainId = 1;
        message_.srcOwner = _from;
        message_.destOwner = _from;
        message_.to = _from;
        message_.value = _value;
        message_.gasLimit = 1_000_000;
        vm.prank(_from);
        (, message_) = Bridge(payable(L2.BRIDGE)).sendMessage{ value: _value }(message_);
        assertEq(_from.balance, 0);
    }

    /// @dev Sends bridged WETH from L2 to L1 through the vault, which burns it.
    /// @param _from The sender, also the owner on both chains.
    /// @param _amount The amount sent.
    /// @return message_ The message as sent.
    function _sendBridgedWethFromL2(
        address _from,
        uint256 _amount
    )
        private
        returns (IBridge.Message memory message_)
    {
        deal(_L2_BRIDGED_WETH, _from, _amount);
        vm.startPrank(_from);
        IERC20(_L2_BRIDGED_WETH).approve(L2.ERC20_VAULT, _amount);
        message_ = ERC20Vault(L2.ERC20_VAULT)
            .sendToken(
                ERC20Vault.BridgeTransferOp({
                    destChainId: 1,
                    destOwner: _from,
                    to: _from,
                    fee: 0,
                    token: _L2_BRIDGED_WETH,
                    gasLimit: 1_000_000,
                    amount: _amount
                })
            );
        vm.stopPrank();
        assertEq(IERC20(_L2_BRIDGED_WETH).balanceOf(_from), 0);
    }

    /// @dev An Ether message from L2 that the L1 bridge receives.
    function _etherFromL2(
        address _recipient,
        uint256 _value
    )
        private
        returns (IBridge.Message memory)
    {
        return _etherMessage(167_000, 1, _recipient, _value);
    }

    /// @dev An Ether message from L1 that the L2 bridge receives.
    function _etherFromL1(
        address _recipient,
        uint256 _value
    )
        private
        returns (IBridge.Message memory)
    {
        return _etherMessage(1, 167_000, _recipient, _value);
    }

    /// @dev A message from `_srcChainId` that delivers `_value` to `_recipient`.
    function _etherMessage(
        uint64 _srcChainId,
        uint64 _destChainId,
        address _recipient,
        uint256 _value
    )
        private
        returns (IBridge.Message memory message_)
    {
        message_.id = _nextMessageId++;
        message_.from = makeAddr("sender on the peer chain");
        message_.srcChainId = _srcChainId;
        message_.srcOwner = message_.from;
        message_.destChainId = _destChainId;
        message_.destOwner = _recipient;
        message_.to = _recipient;
        message_.value = _value;
        message_.gasLimit = 1_000_000;
    }

    /// @dev The bridge can still send to `_peerChainId`.
    function _assertStillSends(Bridge _bridge, uint64 _peerChainId) private {
        uint64 nextMessageId = _bridge.nextMessageId();
        IBridge.Message memory outbound;
        outbound.destChainId = _peerChainId;
        outbound.srcOwner = address(this);
        outbound.destOwner = address(this);
        outbound.to = address(this);
        outbound.gasLimit = 1_000_000;
        _bridge.sendMessage(outbound);
        assertEq(_bridge.nextMessageId(), nextMessageId + 1);
    }

    // ---------------------------------------------------------------
    // Implementations and upgrades
    // ---------------------------------------------------------------

    /// @dev Executes Proposal0030D's L1 batch the way the DAO controller will: the upgrade, then
    /// the sendMessage that BuildProposal appends, through the just-upgraded bridge.
    /// @return impl_ The implementation the L1 bridge now runs.
    function _upgradeL1() private returns (address impl_) {
        Proposal0030DHarness harness = new Proposal0030DHarness();
        impl_ = _l1BridgeImpl(harness);
        Controller.Action[] memory actions = harness.placeholdersPending()
            ? harness.standInAllActions(impl_, makeAddr("L2 bridge implementation"))
            : harness.committedAllActions();
        assertEq(actions.length, 2);
        _executeAs(L1.DAO_CONTROLLER, actions);
        assertEq(_implementationOf(L1.BRIDGE), impl_);
    }

    /// @dev The implementation the L1 bridge upgrades to: the proposal's constant once it names a
    /// deployed contract, otherwise one built here the way `DeployProposal0030DL1` builds it.
    function _l1BridgeImpl(Proposal0030DHarness _harness) private returns (address impl_) {
        impl_ = _harness.BRIDGE_NEW_IMPL_L1();
        if (impl_ == address(0)) {
            console2.log("Proposal0030D L1 constant is a placeholder; building the contract");
            impl_ = address(
                new Bridge(
                    L1.SHARED_RESOLVER,
                    L1.SIGNAL_SERVICE,
                    L1.QUOTA_MANAGER,
                    L1.MULTISIG_ADMIN_TAIKO_ETH,
                    true
                )
            );
        }
        assertGt(impl_.code.length, 0, "not deployed");
        _assertL1Addresses(Bridge(payable(impl_)));
        assertTrue(Bridge(payable(impl_)).recallEnabled());
    }

    /// @dev The implementation the L2 bridge upgrades to: the proposal's constant once it names a
    /// deployed contract, otherwise one built here the way `DeployProposal0030DL2` builds it.
    function _l2BridgeImpl(Proposal0030DHarness _harness) private returns (address impl_) {
        impl_ = _harness.BRIDGE_NEW_IMPL_L2();
        if (impl_ == address(0)) {
            console2.log("Proposal0030D L2 constant is a placeholder; building the contract");
            impl_ = address(
                new Bridge(L2.SHARED_RESOLVER, L2.SIGNAL_SERVICE, address(0), address(0), true)
            );
        }
        assertGt(impl_.code.length, 0, "not deployed");
        _assertL2Addresses(Bridge(payable(impl_)));
        assertTrue(Bridge(payable(impl_)).recallEnabled());
    }

    function _assertL1Addresses(Bridge _bridge) private view {
        assertEq(_bridge.resolver(), L1.SHARED_RESOLVER);
        assertEq(address(_bridge.signalService()), L1.SIGNAL_SERVICE);
        assertEq(address(_bridge.quotaManager()), L1.QUOTA_MANAGER);
        assertEq(_bridge.pauser(), L1.MULTISIG_ADMIN_TAIKO_ETH);
    }

    function _assertL2Addresses(Bridge _bridge) private view {
        assertEq(_bridge.resolver(), L2.SHARED_RESOLVER);
        assertEq(address(_bridge.signalService()), L2.SIGNAL_SERVICE);
        assertEq(address(_bridge.quotaManager()), address(0));
        assertEq(_bridge.pauser(), address(0));
    }

    /// @dev The bridge's vault-lock check asks only the addresses the resolver holds under the
    /// three vault names, so it covers the live vaults only if they are registered there.
    /// @param _resolver The chain's shared resolver, which the bridge resolves names through.
    /// @param _chainId The forked chain.
    /// @param _vaults The chain's ERC20, ERC721 and ERC1155 vaults.
    function _assertResolverNamesTheVaults(
        address _resolver,
        uint256 _chainId,
        address[3] memory _vaults
    )
        private
        view
    {
        DefaultResolver resolver = DefaultResolver(_resolver);
        assertEq(resolver.resolve(_chainId, LibNames.B_ERC20_VAULT, true), _vaults[0]);
        assertEq(resolver.resolve(_chainId, LibNames.B_ERC721_VAULT, true), _vaults[1]);
        assertEq(resolver.resolve(_chainId, LibNames.B_ERC1155_VAULT, true), _vaults[2]);
    }

    /// @dev The quota available for `_token` on the L1 quota manager right now.
    function _quota(address _token) private view returns (uint256) {
        return QuotaManager(L1.QUOTA_MANAGER).availableQuota(_token, 0);
    }

    // ---------------------------------------------------------------
    // Fork plumbing
    // ---------------------------------------------------------------

    /// @dev Forks Ethereum, or marks the test skipped when `L1_FORK_URL` is unset. Fails unless the
    /// bridge runs the Proposal0025 or Proposal0027 implementation; with `_applyProposal0027`,
    /// executes Proposal0027 first if it has not executed, mocks the signal proofs, and refills
    /// every quota.
    /// @param _applyProposal0027 Whether to bring the bridge to Proposal0027's implementation.
    /// @return forked_ True when a fork was selected and the test should continue.
    function _forkL1(bool _applyProposal0027) private returns (bool forked_) {
        if (!_fork("L1_FORK_URL", 1, L1.BRIDGE, _P25_BRIDGE_IMPL_L1, _P27_BRIDGE_IMPL_L1)) {
            return false;
        }
        if (!_applyProposal0027) return true;

        if (_implementationOf(L1.BRIDGE) == _P25_BRIDGE_IMPL_L1) {
            console2.log("Proposal0027 has not executed on Ethereum; executing it first");
            _executeAs(L1.DAO_CONTROLLER, new Proposal0027Harness().committedAllActions());
            assertEq(_implementationOf(L1.BRIDGE), _P27_BRIDGE_IMPL_L1);
        }
        _mockSignalProofs(L1.SIGNAL_SERVICE, 167_000, L2.BRIDGE);
        // Start from full quotas, whatever the fork's recent traffic left.
        vm.warp(block.timestamp + 24 hours);
        return true;
    }

    /// @dev Forks Taiko, or marks the test skipped when `L2_FORK_URL` is unset, mocks the signal
    /// proofs, and delivers Proposal0027's L2 message first if it has not been delivered.
    /// @return forked_ True when a fork was selected and the test should continue.
    function _forkL2() private returns (bool forked_) {
        if (!_fork("L2_FORK_URL", 167_000, L2.BRIDGE, _P25_BRIDGE_IMPL_L2, _P27_BRIDGE_IMPL_L2)) {
            return false;
        }
        _mockSignalProofs(L2.SIGNAL_SERVICE, 1, L1.BRIDGE);

        if (_implementationOf(L2.BRIDGE) == _P25_BRIDGE_IMPL_L2) {
            console2.log("Proposal0027 has not executed on Taiko; delivering its message first");
            Proposal0027Harness p27 = new Proposal0027Harness();
            IBridge.Message memory message =
                p27.decodeSendMessage(p27.committedAllActions()[1].data);
            message.id = _nextMessageId++;
            message.from = L1.DAO_CONTROLLER;
            message.srcChainId = 1;
            vm.prank(L2.PERMISSIONLESS_EXECUTOR);
            (IBridge.Status status,) = Bridge(payable(L2.BRIDGE)).processMessage(message, "");
            assertEq(uint8(status), uint8(IBridge.Status.DONE));
            assertEq(_implementationOf(L2.BRIDGE), _P27_BRIDGE_IMPL_L2);
        }
        return true;
    }

    /// @dev Stand in for message proofs while keeping the Bridge's zero-app control live.
    /// @param _signalService The chain's signal service.
    /// @param _peerChainId The chain whose bridge sent the signals.
    /// @param _peerBridge The peer Bridge that emitted them.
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
    function _executeAs(address _controller, Controller.Action[] memory _actions) private {
        for (uint256 i; i < _actions.length; ++i) {
            vm.prank(_controller);
            (bool success,) = _actions[i].target.call{ value: _actions[i].value }(_actions[i].data);
            assertTrue(success, string.concat("action ", vm.toString(i), " reverted"));
        }
    }

    /// @dev Selects a fork of `_envVar` at its latest block, or marks the test skipped when
    /// `_envVar` is unset. Fails unless the fork is chain `_chainId` and its bridge runs
    /// `_p25Impl` or `_p27Impl`.
    function _fork(
        string memory _envVar,
        uint256 _chainId,
        address _bridge,
        address _p25Impl,
        address _p27Impl
    )
        private
        returns (bool forked_)
    {
        string memory url = vm.envOr(_envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(_envVar, " is not set"));
            return false;
        }
        vm.createSelectFork(url);
        assertEq(block.chainid, _chainId, string.concat(_envVar, " is not the expected chain"));
        address impl = _implementationOf(_bridge);
        assertTrue(
            impl == _p25Impl || impl == _p27Impl,
            "the bridge runs neither the Proposal0025 nor the Proposal0027 implementation"
        );
        return true;
    }

    /// @dev Reads a proxy's EIP-1967 implementation slot.
    function _implementationOf(address _proxy) private view returns (address impl_) {
        impl_ = address(uint160(uint256(vm.load(_proxy, _IMPL_SLOT))));
    }
}
