// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @dev The owner's `setMinStake`, and the registration, top-up and block-start checks that read
/// minStake after it changes. m is `MIN_STAKE`.
contract EtnaStakingSetMinStakeTest is EtnaStakingTestBase {
    /// @dev K_i is the key of private key i.
    uint256 private constant _K1 = 1;
    uint256 private constant _K2 = 2;
    uint256 private constant _K3 = 3;
    uint256 private constant _K4 = 4;
    uint256 private constant _K5 = 5;

    uint256 private constant _M = MIN_STAKE;

    // ---------------------------------------------------------------
    // Raising minStake
    // ---------------------------------------------------------------

    /// @dev Bonds 0 to 3 hold seats 0 to 3 with m, 2m, 2m - 1 and 3m, each with one miss; bond 4
    /// has exited. Raising minStake to 2m releases seats 0 and 2 only.
    function test_setMinStake_RaiseReleasesExactlyTheSeatedBondsBelowIt() external {
        _seatFourAndExitOne();
        uint256 held = token.balanceOf(address(staking));

        vm.recordLogs();
        vm.expectEmit(address(staking));
        emit IEtnaStaking.MinStakeUpdated(2 * _M);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatReleased(0, 0);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatReleased(2, 2);
        _setMinStake(2 * _M);
        assertEq(_stakingLogs(vm.getRecordedLogs()), 3, "the update and one event per release");

        assertEq(staking.minStake(), 2 * _M, "stored");
        for (uint256 bondId; bondId < 4; bondId += 2) {
            uint8 seat = uint8(bondId);
            IEtnaStaking.Bond memory bond = staking.bondAt(bondId);
            assertFalse(bond.holdsSeat, "the record holds no seat");
            assertEq(bond.exitHeight, NO_EXIT, "no exit set");
            _assertSeatOfBond(bondId, false, 0, "released");
            _assertBondInSeat(seat, false, 0, "the seat is empty");
            assertEq(staking.missCount(seat), 0, "the seat's count is reset");
            address ckAddr = EtnaTestKeys.ckAddr(bondId + 1);
            assertEq(_keySeatWord(ckAddr), bytes32(0), "the key-to-seat word is zero");
            _assertBondForKey(ckAddr, true, bondId, "the key keeps its bond");
        }
        assertEq(staking.bondAt(0).effStake, _M, "bond 0 keeps its stake");
        assertEq(staking.bondAt(2).effStake, 2 * _M - 1, "bond 2 keeps its stake");

        _assertSeatOfBond(1, true, 1, "bond 1, exactly at the new value, keeps its seat");
        _assertSeatOfBond(3, true, 3, "bond 3 keeps its seat");
        assertEq(staking.missCount(1), 1, "seat 1 keeps its count");
        assertEq(staking.missCount(3), 1, "seat 3 keeps its count");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(_K2)), bytes32(uint256(0x0101)), "seat 1 word");
        _assertSeatOfBond(4, false, 0, "the exited bond stays seatless");
        assertEq(token.balanceOf(address(staking)), held, "no stake moves");
        assertEq(token.balanceOf(SLASH_SINK), 0, "nothing to slashSink");
    }

    function test_setMinStake_ReleasedBondCanTopUpOrExit() external {
        _seatFourAndExitOne();
        _setMinStake(2 * _M);

        _fund(Bob, _M);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.TopUpDeposited(0, _M);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatTaken(0, 0);
        vm.prank(Bob);
        staking.topUp(0, _M);
        _assertSeatOfBond(0, true, 0, "bond 0 back in seat 0 at 2m");

        vm.recordLogs();
        vm.expectEmit(address(staking));
        emit IEtnaStaking.ExitRequested(2, block.number);
        vm.prank(Carol);
        staking.requestExit(2);
        assertEq(_stakingLogs(vm.getRecordedLogs()), 1, "no seat to release");
        assertEq(staking.bondAt(2).exitHeight, block.number, "exit at the current block");
        _assertBondInSeat(2, false, 0, "seat 2 stays empty");
    }

    function test_setMinStake_MaxReleasesEverySeatAndStopsRegistration() external {
        _register(_K1, Bob, _M);
        _register(_K2, Bob, 2 * _M);
        _register(_K3, Carol, 1e27);

        vm.recordLogs();
        _setMinStake(type(uint256).max);
        assertEq(_stakingLogs(vm.getRecordedLogs()), 4, "the update and three releases");
        assertEq(staking.minStake(), type(uint256).max, "stored");
        for (uint8 seat; seat < 3; ++seat) {
            _assertBondInSeat(seat, false, 0, "every seat released");
            _assertSeatOfBond(seat, false, 0, "no bond holds a seat");
        }

        _fund(Alice, 1e27);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K4);
        bytes memory pop = EtnaVoteKeys.popSig(_K4, staking, Alice);
        vm.expectRevert(IEtnaStaking.StakeTooLow.selector);
        vm.prank(Alice);
        staking.register(publicKey, 1e27, pop);
        assertEq(staking.bondCount(), 3, "no bond issued");
    }

    // ---------------------------------------------------------------
    // Lowering minStake
    // ---------------------------------------------------------------

    function test_setMinStake_LowerSeatsNobodyThenOneUnitTopUpReseats() external {
        _register(_K1, Bob, _M);
        _register(_K2, Carol, _M);
        _setMinStake(2 * _M);

        vm.recordLogs();
        vm.expectEmit(address(staking));
        emit IEtnaStaking.MinStakeUpdated(_M);
        _setMinStake(_M);
        assertEq(_stakingLogs(vm.getRecordedLogs()), 1, "only the update");
        for (uint8 i; i < 2; ++i) {
            _assertSeatOfBond(i, false, 0, "still seatless");
            _assertBondInSeat(i, false, 0, "still empty");
        }

        _fund(Carol, 1);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatTaken(1, 0);
        vm.prank(Carol);
        staking.topUp(1, 1);
        _assertSeatOfBond(1, true, 0, "bond 1 takes the lowest empty seat");
        assertEq(staking.bondAt(1).effStake, _M + 1, "effStake");
    }

    function test_topUp_RevertWhen_NoEmptySeatAfterLowering() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.nMax = 2;
        staking = _deploy(cfg);
        _register(_K1, Bob, _M);
        _register(_K2, Bob, _M);
        _setMinStake(2 * _M);
        _register(_K3, Carol, 2 * _M);
        _register(_K4, Carol, 2 * _M);
        _setMinStake(_M);

        _fund(Bob, 1);
        vm.expectRevert(IEtnaStaking.NoEmptySeat.selector);
        vm.prank(Bob);
        staking.topUp(0, 1);
        assertEq(staking.bondAt(0).effStake, _M, "effStake unchanged");
        _assertSeatOfBond(0, false, 0, "still seatless");
    }

    // ---------------------------------------------------------------
    // Authority and bound
    // ---------------------------------------------------------------

    function test_setMinStake_RevertWhen_BelowVpUnit() external {
        vm.expectRevert(IEtnaStaking.InvalidConfig.selector);
        _setMinStake(VP_UNIT - 1);
        vm.expectRevert(IEtnaStaking.InvalidConfig.selector);
        _setMinStake(0);
        assertEq(staking.minStake(), _M, "unchanged");

        vm.expectEmit(address(staking));
        emit IEtnaStaking.MinStakeUpdated(VP_UNIT);
        _setMinStake(VP_UNIT);
        assertEq(staking.minStake(), VP_UNIT, "vpUnit itself is accepted");
    }

    function test_setMinStake_RevertWhen_NotOwner() external {
        _register(_K1, Bob, _M);
        address[3] memory callers = [Alice, Bob, SYSTEM_CALLER];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            staking.setMinStake(2 * _M);
        }
        assertEq(staking.minStake(), _M, "unchanged");
        _assertSeatOfBond(0, true, 0, "no release");
    }

    // ---------------------------------------------------------------
    // Reads of the current value
    // ---------------------------------------------------------------

    function test_register_UsesTheCurrentMinStake() external {
        _setMinStake(2 * _M);
        _fund(Bob, 2 * _M);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K1);
        bytes memory pop = EtnaVoteKeys.popSig(_K1, staking, Bob);
        vm.expectRevert(IEtnaStaking.StakeTooLow.selector);
        vm.prank(Bob);
        staking.register(publicKey, 2 * _M - 1, pop);
        vm.prank(Bob);
        assertEq(staking.register(publicKey, 2 * _M, pop), 0, "the raised value is enough");

        _setMinStake(_M / 2);
        assertEq(_register(_K2, Carol, _M / 2), 1, "the lowered value is enough");
    }

    /// @dev missLimit 1: a 10% penalty takes 2m to 1.8m, below the raised 1.9m.
    function test_onBlockStart_ReleasesBelowTheRaisedMinStake() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.missLimit = 1;
        staking = _deploy(cfg);
        uint256 bondId = _register(_K1, Bob, 2 * _M);
        _setMinStake(19 * _M / 10);
        _assertSeatOfBond(bondId, true, 0, "2m is above 1.9m");

        _blockStart(1, 0x1);

        assertEq(staking.bondAt(bondId).effStake, 18 * _M / 10, "loses 10%");
        _assertSeatOfBond(bondId, false, 0, "released below 1.9m");
        assertEq(staking.bondAt(bondId).exitHeight, NO_EXIT, "no exit set");
        assertEq(token.balanceOf(SLASH_SINK), 2 * _M / 10, "the penalty");
    }

    /// @dev missLimit 1: a 10% penalty takes m to 0.9m, exactly the lowered value.
    function test_onBlockStart_KeepsTheSeatAtTheLoweredMinStake() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.missLimit = 1;
        staking = _deploy(cfg);
        uint256 bondId = _register(_K1, Bob, _M);
        _setMinStake(9 * _M / 10);

        _blockStart(1, 0x1);

        assertEq(staking.bondAt(bondId).effStake, 9 * _M / 10, "loses 10%");
        _assertSeatOfBond(bondId, true, 0, "kept at 0.9m");
    }

    /// @dev Block 2's call is the first full store; block 3's is not due; block 128's is.
    function test_setMinStake_SnapshotChangesOnlyAtTheNextFullStore() external {
        _register(_K1, Bob, _M);
        _register(_K2, Bob, 2 * _M);
        _blockStart(0, 0);
        assertEq(block.number, 2, "the first call");
        (, uint256 total, IEtnaStaking.SeatMember[] memory members) = staking.snapshot();
        assertEq(members.length, 2, "both bonds in the snapshot");
        assertEq(total, 3 * _M, "both stakes");

        _setMinStake(2 * _M);
        _blockStart(0, 0);
        (, total, members) = staking.snapshot();
        assertEq(members.length, 2, "not due: the released bond stays in the snapshot");
        assertEq(total, 3 * _M, "not due: the total is kept");

        vm.roll(127);
        _blockStart(0, 0);
        (, total, members) = staking.snapshot();
        assertEq(members.length, 1, "due: only bond 1");
        assertEq(members[0].seat, 1, "bond 1's seat");
        assertEq(total, 2 * _M, "due: bond 1's stake");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Counts the staking contract's logs; the test's own `emit`s are recorded too.
    function _stakingLogs(Vm.Log[] memory _logs) private view returns (uint256 n_) {
        for (uint256 i; i < _logs.length; ++i) {
            if (_logs[i].emitter == address(staking)) ++n_;
        }
    }

    function _seatFourAndExitOne() private {
        _register(_K1, Bob, _M);
        _register(_K2, Bob, 2 * _M);
        _register(_K3, Carol, 2 * _M - 1);
        _register(_K4, Carol, 3 * _M);
        _requestExit(_register(_K5, David, _M));
        _blockStart(0, 0xF);
        for (uint8 seat; seat < 4; ++seat) {
            assertEq(staking.missCount(seat), 1, "one miss per seat");
        }
    }
}
