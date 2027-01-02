// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "test/layer2/etna/EtnaVoteKeys.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

contract SeatRaceTraceTest is EtnaStakingTestBase {
    uint256 private constant TOP = VP_UNIT / 5;
    uint256 private constant ENTRY = 3 * VP_UNIT;

    // A (key 4) tops up bond 3. B (key 5) registers bond 4.
    uint256 private loser;
    uint256 private exitedAt;
    uint256 private savedKey;

    function test_race1() external {
        _trace(1);
    }

    function test_race2() external {
        _trace(2);
    }

    function test_race3() external {
        _trace(3);
    }

    function test_race4() external {
        _trace(4);
    }

    function _trace(uint256 mode) private {
        IEtnaStaking.Config memory cfg = _config();
        cfg.nMax = 4;
        cfg.missLimit = 3;
        cfg.missReleaseLimit = 3;
        staking = _deploy(cfg, VP_UNIT);
        vm.roll(122);
        for (uint256 pk = 1; pk <= 4; ++pk) {
            assertEq(_register(pk, vm.addr(pk), 2 * VP_UNIT), pk - 1);
        }
        _blockStart(0, 0);
        savedKey = 4;
        if (vm.envExists("ETNA_RACE_STEPS")) {
            uint256[] memory steps = vm.envOr("ETNA_RACE_STEPS", ",", new uint256[](0));
            require(steps.length % 5 == 0, "incomplete input");
            for (uint256 i; i < steps.length; i += 5) {
                if (steps[i] == mode) {
                    _step(mode, steps[i + 1], steps[i + 2], steps[i + 3], steps[i + 4]);
                }
            }
        } else {
            uint256 release = mode <= 2 ? 127 : 128;
            for (uint256 h = 124; h <= 132; ++h) {
                uint256 missing = h >= release - 2 && h <= release + 2 ? 1 : 0;
                uint256 action = h == release ? (mode % 2 == 1 ? 1 : 2) : h == release + 1 ? 3 : 0;
                _step(mode, h, missing, action, _bitmap(missing));
            }
        }
        assertEq(vm.getBlockNumber(), 132);
        assertEq(loser, 0);
        assertEq(_bondCount(), 5);
    }

    // Only A can miss. A vote maps to the seat held in the parent post-state.
    function _bitmap(uint256 missing) private view returns (uint256) {
        uint256 word = uint256(_keySeatWord(vm.addr(4)));
        return missing == 0 || word == 0 ? 0 : uint256(1) << (word >> 8);
    }

    function _step(
        uint256 mode,
        uint256 h,
        uint256 missing,
        uint256 action,
        uint256 bitmap
    )
        private
    {
        require(missing <= 1 && action <= 3, "bad step");
        assertEq(bitmap, _bitmap(missing));
        uint256[20] memory row;
        row[0] = mode;
        row[1] = h;
        row[2] = missing;
        row[3] = action;
        row[4] = bitmap;
        uint256 prior = bitmap == 0 ? 0 : staking.missCount(bitmap == 2 ? 1 : 3);
        _blockStart(0, uint128(bitmap));
        assertEq(vm.getBlockNumber(), h);
        if (h == 128) {
            // The full store observes the automatic release before either transaction.
            (bool held, uint256 id) = staking.bondInSeat(3);
            savedKey = held ? id + 1 : 0;
        }
        if (action != 0) row[5] = _act(h, action);
        row[6] = uint256(_keySeatWord(vm.addr(4)));
        row[7] = uint256(_keySeatWord(vm.addr(5)));
        row[8] = staking.missCount(1);
        row[9] = staking.missCount(3);
        assertEq(staking.missCount(0), 0);
        assertEq(staking.missCount(2), 0);
        assertEq(row[8], bitmap == 2 ? (prior + 1) % 3 : 0);
        assertEq(row[9], bitmap == 8 ? (prior + 1) % 3 : 0);
        _live(row);
        _snapshot(row);
        console2.log(string.concat("RACE ", vm.toString(abi.encode(row))));
    }

    function _act(uint256 h, uint256 action) private returns (uint256) {
        uint8 seat;
        uint256 expected;
        if (action == 3) {
            // Free in descending order. The retry must take the lower seat.
            _requestExit(2);
            _requestExit(1);
            exitedAt = h;
            expected = loser;
            _attempt(loser, true);
            loser = 0;
            seat = 1;
        } else {
            _assertBondInSeat(3, false, 0, "released");
            _fund(vm.addr(4), TOP);
            _fund(vm.addr(5), ENTRY);
            expected = action;
            loser = 3 - action;
            _attempt(action, true);
            _attempt(loser, false);
            seat = 3;
        }
        (bool occupied, uint256 id) = staking.bondInSeat(seat);
        assertTrue(occupied);
        assertEq(id, expected + 2);
        return id - 2;
    }

    function _attempt(uint256 who, bool succeeds) private {
        require(who == 1 || who == 2, "no contender");
        address owner = vm.addr(who + 3);
        uint256 amount = who == 1 ? TOP : ENTRY;
        uint256 balance = token.balanceOf(address(staking));
        assertEq(token.balanceOf(owner), amount);
        if (who == 1) {
            if (!succeeds) vm.expectRevert(EtnaStaking.NoEmptySeat.selector);
            vm.prank(owner);
            staking.topUp(3, amount);
        } else {
            bytes memory key = EtnaTestKeys.publicKey(5);
            bytes memory pop = EtnaVoteKeys.popSig(5, staking, owner);
            if (!succeeds) vm.expectRevert(EtnaStaking.NoEmptySeat.selector);
            vm.prank(owner);
            staking.register(key, amount, pop);
        }
        // The loser keeps the original funding for the retry.
        assertEq(token.balanceOf(owner), succeeds ? 0 : amount);
        assertEq(token.balanceOf(address(staking)), succeeds ? balance + amount : balance);
    }

    function _units(uint256 amount) private pure returns (uint256) {
        assertEq(amount % (VP_UNIT / 1000), 0);
        return amount / (VP_UNIT / 1000);
    }

    function _live(uint256[20] memory row) private {
        uint256 balance;
        uint256 mask;
        row[10] = _units(staking.bondAt(3).effStake);
        row[11] = _units(staking.bondAt(4).effStake);
        row[12] = _bondCount();
        row[13] = _units(token.balanceOf(SLASH_SINK));
        assertEq(row[10], loser == 1 ? 1800 : 2000);
        assertEq(row[11], row[13] != 0 && loser != 2 ? 3000 : 0);
        assertEq(row[12], row[11] == 0 ? 4 : 5);
        assertEq(row[13], loser != 0 || exitedAt != 0 ? 200 : 0);
        for (uint256 pk = 1; pk <= 5; ++pk) {
            address key = vm.addr(pk);
            IEtnaStaking.Bond memory bond = staking.bondAt(pk - 1);
            bool issued = pk <= row[12];
            _assertBondForKey(key, issued, issued ? pk - 1 : 0, "key");
            assertEq(bond.owner, issued ? key : address(0));
            if (issued) {
                (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(pk);
                assertEq(bond.ckPrefix, prefix);
                assertEq(bond.ckX, x);
                bool exited = exitedAt != 0 && (pk == 2 || pk == 3);
                assertEq(bond.exitHeight, exited ? exitedAt : NO_EXIT);
                assertEq(bond.holdsSeat, !exited && !(pk == 4 && loser == 1));
                if (pk <= 3) assertEq(bond.effStake, 2 * VP_UNIT);
                balance += bond.effStake;
            } else {
                assertFalse(bond.holdsSeat);
                assertEq(bond.exitHeight, 0);
            }
            if (bond.holdsSeat) {
                if (pk <= 3) assertEq(bond.seat, pk - 1);
                _assertBondInSeat(bond.seat, true, pk - 1, "seat");
                mask |= uint256(1) << bond.seat;
                assertEq(uint256(_keySeatWord(key)), 1 + 256 * uint256(bond.seat));
            } else {
                assertEq(bond.seat, 0);
                assertEq(_keySeatWord(key), bytes32(0));
            }
        }
        if (exitedAt != 0) _assertBondInSeat(2, false, 0, "vacant");
        row[14] = uint128(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))));
        assertEq(row[14], mask);
        assertEq(mask, exitedAt == 0 ? 15 : 11);
        assertEq(token.balanceOf(address(staking)), balance);
    }

    function _snapshot(uint256[20] memory row) private {
        IEtnaStaking.SeatMember[] memory members;
        (row[15], row[17], members) = staking.snapshot();
        row[16] = uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
        row[17] = _units(row[17]);
        assertEq(row[15], row[1]);
        assertEq(row[16], row[1] < 128 ? 123 : 128);
        assertEq(members.length, savedKey == 0 ? 3 : 4);
        assertEq(row[17], savedKey == 0 ? 6000 : savedKey == 4 ? 8000 : 9000);
        for (uint256 i; i < members.length; ++i) {
            IEtnaStaking.SeatMember memory member = members[i];
            uint256 pk = i < 3 ? i + 1 : savedKey;
            (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(pk);
            assertEq(member.seat, i);
            assertEq(member.ckPrefix, prefix);
            assertEq(member.ckX, x);
            assertEq(member.power, pk == 5 ? 3 : 2);
            if (pk == 4 || pk == 5) row[14 + pk] = 1 + 256 * uint256(member.seat);
        }
    }
}
