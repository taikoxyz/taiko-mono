// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

contract RosterWireTraceTest is EtnaStakingTestBase {
    uint8 private aSeat;
    uint256 private power;
    uint256 private initialSink;

    function test_roster1() external {
        _trace(1);
    }

    function test_roster2() external {
        _trace(2);
    }

    function test_roster3() external {
        _trace(3);
    }

    function test_roster4() external {
        _trace(4);
    }

    function test_roster5() external {
        _trace(5);
    }

    function test_roster6() external {
        _trace(6);
    }

    function _trace(uint256 mode) private {
        uint256 profile = (mode + 1) / 2;
        power = 2 + (mode - 1) % 2;
        IEtnaStaking.Config memory cfg = _config();
        if (profile == 2) cfg.missLimit = 1;
        staking = _deploy(cfg, VP_UNIT);
        initialSink = token.balanceOf(SLASH_SINK);
        vm.roll(126);
        for (uint256 h = 127; h <= 130; ++h) {
            _blockStart(0, 0);
            if (h == 127) {
                // The first two bond ids also identify the seats taken at registration.
                aSeat = profile == 2 ? 1 : 0;
                if (profile == 2) assertEq(_register(3, vm.addr(3), power * VP_UNIT), 0);
                assertEq(_register(2, vm.addr(2), VP_UNIT), aSeat);
                if (profile != 2) assertEq(_register(3, vm.addr(3), power * VP_UNIT), 1);
            }
            if (h == 130 && profile == 3) {
                _requestExit(aSeat);
                assertEq(_register(4, vm.addr(4), VP_UNIT), 2);
            }
            _observe(mode, h, 0);
        }

        // Both candidate bitmaps start from the very same parent post-state.
        uint256 parent = vm.snapshotState();
        _blockStart(0, 0);
        _observe(mode, 131, 0);
        if (profile != 3) {
            assertTrue(vm.revertToState(parent));
            uint128 bit = uint128(1) << aSeat;
            _blockStart(0, bit);
            _observe(mode, 131, bit);
        }
        if (power == 3) {
            // Continue the branch where B alone commits. A's key can lose
            // its seat at 131 even though the stored committee still names A.
            uint128 bit = _missA();
            _blockStart(0, bit);
            _observe(mode, 132, bit);

            // Only a still-seated A can distinguish the two commits at 132.
            // At 134 a present vote resets both histories to the same state.
            bit = _missA();
            bytes memory absent;
            if (bit != 0) {
                parent = vm.snapshotState();
                absent = _continue(mode, bit);
                assertTrue(vm.revertToState(parent));
            }
            bytes memory present = _continue(mode, 0);
            if (bit != 0) assertEq(absent, present);
        }
    }

    function _missA() private view returns (uint128) {
        uint256 word = uint256(_keySeatWord(vm.addr(2)));
        return word == 0 ? 0 : uint128(1) << (word >> 8);
    }

    function _continue(uint256 mode, uint128 bitmap) private returns (bytes memory) {
        _blockStart(0, bitmap);
        _observe(mode, 133, bitmap);
        // The next proposer can commit 133 before receiving A's signature.
        // Preserve the actual parent even when both branches use the same bit.
        uint128 bit = _missA();
        if (bit != 0) {
            uint256 parent = vm.snapshotState();
            _blockStart(0, bit);
            _logRow(_readRow(mode, 134, bit), bitmap);
            assertTrue(vm.revertToState(parent));
        }
        _blockStart(0, 0);
        bytes memory present = _readRow(mode, 134, 0);
        _logRow(present, bitmap);
        return present;
    }

    function _observe(uint256 mode, uint256 height, uint128 bitmap) private {
        _logRow(_readRow(mode, height, bitmap), 0);
    }

    function _logRow(bytes memory row, uint256 from133) private pure {
        console2.log(string.concat("ROSTER ", vm.toString(bytes.concat(row, abi.encode(from133)))));
    }

    function _readRow(
        uint256 mode,
        uint256 height,
        uint128 bitmap
    )
        private
        returns (bytes memory)
    {
        uint256[271] memory row;
        row[0] = mode;
        row[1] = vm.getBlockNumber();
        assertEq(row[1], height);
        row[2] = bitmap;
        row[3] = uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
        assertEq(row[3], height == 127 ? 127 : 128);
        _live(row);
        _snapshot(row);
        return abi.encode(row);
    }

    function _live(uint256[271] memory row) private {
        bool replaced = row[0] >= 5 && row[1] >= 130;
        row[4] = uint256(_keySeatWord(vm.addr(2)));
        row[5] = uint256(_keySeatWord(vm.addr(3)));
        row[6] = uint256(_keySeatWord(vm.addr(4)));
        IEtnaStaking.Bond memory a = _bond(2, aSeat, aSeat);
        IEtnaStaking.Bond memory b = _bond(3, 1 - aSeat, 1 - aSeat);
        assertTrue(b.holdsSeat);
        assertEq(b.effStake, power * VP_UNIT);
        assertEq(b.exitHeight, NO_EXIT);
        assertEq(a.exitHeight, replaced ? 130 : NO_EXIT);
        assertEq(a.holdsSeat, !replaced && a.effStake >= VP_UNIT);
        row[7] = a.effStake;
        // A released bond no longer remembers its seat. Read the original
        // slot even when vacant. After replacement that slot belongs to C.
        row[8] = replaced ? 0 : staking.missCount(aSeat);
        row[9] = staking.missCount(b.seat);
        uint256 balance = a.effStake + b.effStake;
        if (replaced) {
            IEtnaStaking.Bond memory c = _bond(4, 2, aSeat);
            assertTrue(c.holdsSeat);
            assertEq(c.effStake, VP_UNIT);
            assertEq(c.exitHeight, NO_EXIT);
            row[10] = staking.missCount(c.seat);
            balance += c.effStake;
        } else {
            _assertBondForKey(vm.addr(4), false, 0, "C");
            assertEq(row[6], 0);
            if (!a.holdsSeat) _assertBondInSeat(aSeat, false, 0, "released");
        }
        row[11] = token.balanceOf(SLASH_SINK) - initialSink;
        row[12] = a.exitHeight == NO_EXIT ? 0 : a.exitHeight;
        assertEq(a.effStake + row[11], VP_UNIT);
        assertEq(token.balanceOf(address(staking)), balance);
    }

    function _bond(
        uint256 pk,
        uint256 id,
        uint8 seat
    )
        private
        returns (IEtnaStaking.Bond memory bond)
    {
        address key = vm.addr(pk);
        _assertBondForKey(key, true, id, "key");
        bond = staking.bondAt(id);
        assertEq(bond.owner, key);
        (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(pk);
        assertEq(bond.ckX, x);
        assertEq(bond.ckPrefix, prefix);
        assertEq(uint256(_keySeatWord(key)), bond.holdsSeat ? 1 + 256 * uint256(seat) : 0);
        if (bond.holdsSeat) {
            assertEq(bond.seat, seat);
            _assertBondInSeat(seat, true, id, "seat");
        }
    }

    function _snapshot(uint256[271] memory row) private {
        // Etna reads T and T + 1, then 128 two-word records after the keySeat mapping.
        for (uint256 i; i < 258; ++i) {
            bytes32 slot = bytes32(uint256(T) + (i < 2 ? i : i + 1));
            row[13 + i] = uint256(vm.load(address(staking), slot));
        }
        (uint256 height, uint256 total, IEtnaStaking.SeatMember[] memory members) =
            staking.snapshot();
        assertEq(row[13], height);
        assertEq(row[14], total);
        assertEq(height, row[1]);
        assertEq(total, height == 127 ? 0 : (power + 1) * VP_UNIT);
        assertEq(members.length, height == 127 ? 0 : 2);
        // The full store at 128 still names A even when C now holds A's seat.
        for (uint256 i; i < members.length; ++i) {
            IEtnaStaking.SeatMember memory member = members[i];
            (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(i == aSeat ? 2 : 3);
            assertEq(member.seat, i);
            assertEq(member.ckPrefix, prefix);
            assertEq(member.ckX, x);
            assertEq(member.power, i == aSeat ? 1 : power);
            assertEq(row[15 + 2 * i], uint256(x));
            assertEq(row[16 + 2 * i], prefix | (uint256(member.power) << 8));
        }
    }
}
