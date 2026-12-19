// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { stdError } from "forge-std/src/StdError.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

contract EtnaStakingLifecycleTest is EtnaStakingTestBase {
    /// @dev K_i is the key of private key i.
    uint256 private constant _K1 = 1;
    uint256 private constant _K2 = 2;

    // ---------------------------------------------------------------
    // topUp
    // ---------------------------------------------------------------

    function test_topUp_AddsAtOnceAndEmits() external {
        uint256 bondId = _register(_K1, Bob, MIN_STAKE);
        IEtnaStaking.Bond memory before = staking.bondAt(bondId);
        uint256 a = 3 ether + 1;
        _fund(Bob, a);

        vm.recordLogs();
        vm.expectEmit(address(staking));
        emit IEtnaStaking.TopUpDeposited(bondId, a);
        vm.prank(Bob);
        staking.topUp(bondId, a);
        assertEq(_logsFrom(vm.getRecordedLogs(), address(staking)), 1, "no other staking event");

        IEtnaStaking.Bond memory bond = staking.bondAt(bondId);
        assertEq(bond.effStake, MIN_STAKE + a, "effStake grows at once");
        assertEq(bond.owner, Bob, "owner unchanged");
        assertEq(bond.ckPrefix, before.ckPrefix, "prefix unchanged");
        assertEq(bond.ckX, before.ckX, "x unchanged");
        assertEq(bond.exitHeight, NO_EXIT, "no exit");
        _assertSeatOfBond(bondId, true, 0, "seat unchanged");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K1), true, bondId, "key unchanged");
        assertEq(token.balanceOf(address(staking)), MIN_STAKE + a, "stake held");
        assertEq(token.balanceOf(Bob), 0, "top-up pulled");
    }

    function test_topUp_RevertWhen_Overflow() external {
        uint256 bondId = _register(_K1, Bob, MIN_STAKE);
        vm.expectRevert(stdError.arithmeticError);
        vm.prank(Bob);
        staking.topUp(bondId, type(uint256).max - MIN_STAKE + 1);
        assertEq(staking.bondAt(bondId).effStake, MIN_STAKE, "effStake unchanged");
    }

    function test_topUp_RevertWhen_NotOwnerZeroExitedOrWithdrawn() external {
        uint256 live = _register(_K1, Bob, MIN_STAKE);
        uint256 leaving = _register(_K2, Bob, MIN_STAKE);
        _fund(Bob, 1);
        _fund(Carol, 1);

        vm.expectRevert(EtnaStaking.NotBondOwner.selector);
        vm.prank(Carol);
        staking.topUp(live, 1);

        vm.expectRevert(EtnaStaking.ZeroAmount.selector);
        vm.prank(Bob);
        staking.topUp(live, 0);

        _requestExit(leaving);
        vm.expectRevert(EtnaStaking.ExitAlreadySet.selector);
        vm.prank(Bob);
        staking.topUp(leaving, 1);

        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.prank(Bob);
        staking.withdraw(leaving, Bob);
        vm.expectRevert(EtnaStaking.NotBondOwner.selector);
        vm.prank(Bob);
        staking.topUp(leaving, 1);

        assertEq(staking.bondAt(live).effStake, MIN_STAKE, "live bond unchanged");
    }

    // ---------------------------------------------------------------
    // requestExit
    // ---------------------------------------------------------------

    /// @dev 2^48 - 1 is the no-exit value, so an exit can be set only below it.
    function test_requestExit_ProceedsBelowTheSentinel() external {
        uint256 first = _register(_K1, Bob, MIN_STAKE);
        uint256 second = _register(_K2, Carol, MIN_STAKE);

        vm.roll(2 ** 48 - 2);
        _requestExit(first);
        assertEq(staking.bondAt(first).exitHeight, 2 ** 48 - 2, "exit at 2^48 - 2");
        _assertSeatOfBond(first, false, 0, "seat released");

        vm.roll(2 ** 48 - 1);
        vm.expectRevert(EtnaStaking.InvalidExitHeight.selector);
        vm.prank(Carol);
        staking.requestExit(second);
        assertEq(staking.bondAt(second).exitHeight, NO_EXIT, "no exit set");
        _assertSeatOfBond(second, true, 1, "seat kept");
    }

    function test_requestExit_ReleasesTheSeatInTheCall() external {
        for (uint256 pk = 11; pk < 16; ++pk) {
            _register(pk, Bob, MIN_STAKE);
        }
        uint256 bondId = _register(_K1, Carol, MIN_STAKE + 5);
        address ckAddr = EtnaTestKeys.ckAddr(_K1);
        assertEq(_keySeatWord(ckAddr), bytes32(uint256(0x0501)), "seat 5 before the exit");

        vm.expectEmit(address(staking));
        emit IEtnaStaking.ExitRequested(bondId);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatReleased(bondId, 5);
        vm.prank(Carol);
        staking.requestExit(bondId);

        _assertSeatOfBond(bondId, false, 0, "bond holds no seat");
        _assertBondInSeat(5, false, 0, "seat 5 empty");
        assertEq(_keySeatWord(ckAddr), bytes32(0), "key-to-seat word cleared to zero");
        IEtnaStaking.Bond memory bond = staking.bondAt(bondId);
        assertEq(bond.exitHeight, block.number, "exit height");
        assertFalse(bond.holdsSeat, "record holds no seat");
        assertEq(bond.seat, 0, "record seat cleared");
        assertEq(bond.effStake, MIN_STAKE + 5, "effStake kept");
        assertEq(bond.owner, Carol, "owner kept");
        _assertBondForKey(ckAddr, true, bondId, "key registration kept");
        for (uint8 seat; seat < 5; ++seat) {
            _assertBondInSeat(seat, true, seat, "other seats unchanged");
        }

        vm.expectRevert(EtnaStaking.ExitAlreadySet.selector);
        vm.prank(Carol);
        staking.requestExit(bondId);

        vm.expectRevert(EtnaStaking.NotBondOwner.selector);
        vm.prank(Bob);
        staking.requestExit(bondId);
        vm.expectRevert(EtnaStaking.NotBondOwner.selector);
        vm.prank(Carol);
        staking.requestExit(0);
    }

    // ---------------------------------------------------------------
    // withdraw
    // ---------------------------------------------------------------

    function test_withdraw_PaysAfterTheDelayAndKeepsIdentity() external {
        uint256 amount = MIN_STAKE + 11;
        uint256 bondId = _register(_K1, Bob, amount);
        IEtnaStaking.Bond memory before = staking.bondAt(bondId);
        uint256 exitAt = block.number;
        _requestExit(bondId);
        vm.roll(exitAt + WITHDRAWAL_DELAY);

        vm.expectEmit(address(staking));
        emit IEtnaStaking.Withdrawn(bondId, Carol, amount);
        vm.prank(Bob);
        staking.withdraw(bondId, Carol);

        assertEq(token.balanceOf(Carol), amount, "to receives effStake");
        assertEq(token.balanceOf(address(staking)), 0, "nothing left");
        IEtnaStaking.Bond memory bond = staking.bondAt(bondId);
        assertEq(bond.owner, address(0), "owner cleared");
        assertEq(bond.effStake, 0, "effStake zero");
        assertEq(bond.exitHeight, exitAt, "exit height kept");
        assertEq(bond.ckPrefix, before.ckPrefix, "prefix kept");
        assertEq(bond.ckX, before.ckX, "x kept");
        assertFalse(bond.holdsSeat, "no seat");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K1), true, bondId, "key registration kept");
        assertFalse(_forfeited(bondId), "forfeiture flag kept");
        assertEq(_bondCount(), 1, "id stays issued");

        vm.expectRevert(EtnaStaking.UnknownBond.selector);
        vm.prank(Bob);
        staking.withdraw(bondId, Bob);
    }

    /// @dev The token rejects a zero recipient.
    function test_withdraw_RevertWhen_NotOwnerOrZeroRecipient() external {
        uint256 bondId = _register(_K1, Bob, MIN_STAKE);
        _requestExit(bondId);
        vm.roll(block.number + WITHDRAWAL_DELAY);

        vm.expectRevert(EtnaStaking.NotBondOwner.selector);
        vm.prank(Carol);
        staking.withdraw(bondId, Carol);

        vm.expectRevert(bytes("ERC20: transfer to the zero address"));
        vm.prank(Bob);
        staking.withdraw(bondId, address(0));

        assertEq(staking.bondAt(bondId).owner, Bob, "not withdrawn");
        vm.prank(Bob);
        staking.withdraw(bondId, Bob);
        assertEq(token.balanceOf(Bob), MIN_STAKE, "paid to the owner");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _logsFrom(
        Vm.Log[] memory _logs,
        address _emitter
    )
        private
        pure
        returns (uint256 n_)
    {
        for (uint256 i; i < _logs.length; ++i) {
            if (_logs[i].emitter == _emitter) ++n_;
        }
    }
}
