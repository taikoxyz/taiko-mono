// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";

contract BondTraceTest is EtnaStakingTestBase {
    function test_bond1() external {
        _trace(1, 2 * VP_UNIT);
    }

    function test_bond2() external {
        _trace(2, 2 * VP_UNIT);
    }

    function test_bond3() external {
        _trace(3, VP_UNIT + 1);
    }

    function test_bond4() external {
        _trace(4, 1_111_111_112);
    }

    function test_bond5() external {
        _trace(5, 2 * VP_UNIT);
    }

    function test_bond6() external {
        _trace(6, VP_UNIT + 1);
    }

    function test_bond7() external {
        _trace(7, 2 * VP_UNIT);
    }

    function test_bond8() external {
        _trace(8, 2 * VP_UNIT);
    }

    function _trace(uint256 mode, uint256 amount) private {
        IEtnaStaking.Config memory cfg = _config();
        if (mode != 8) {
            cfg.missLimit = 3;
            cfg.missReleaseLimit = mode == 5 ? 6 : 7;
        }
        staking = _deploy(cfg, VP_UNIT);
        if (vm.envOr("ETNA_STAKING_PAUSED", false)) {
            vm.prank(STAKING_OWNER);
            staking.pause();
            assertTrue(staking.paused());
        }
        vm.roll(120);
        uint256 id = _register(1, vm.addr(1), amount);
        _blockStart(0, 0);
        if (vm.envExists("ETNA_BOND_STEPS")) {
            // A row supplies one bit for the entire interval and a deposit
            // in its final block. Never skip an intervening system call.
            uint256[] memory steps = vm.envOr("ETNA_BOND_STEPS", ",", new uint256[](0));
            require(steps.length % 4 == 0, "incomplete input");
            for (uint256 i; i < steps.length; i += 4) {
                if (steps[i] != mode) continue;
                uint256 h = steps[i + 1];
                require(h > vm.getBlockNumber() && h <= 11_008 && steps[i + 2] <= 1, "bad step");
                uint128 bit = uint128(steps[i + 2]);
                for (uint256 j = vm.getBlockNumber(); j < h; ++j) {
                    _blockStart(0, bit);
                }
                _observe(id, mode, h, bit, steps[i + 3]);
            }
        } else if (mode == 8) {
            // Count from the first miss after 121, with the reference limits.
            uint256[16] memory stops = [
                uint256(122),
                3720,
                3721,
                3722,
                3839,
                3840,
                7320,
                7321,
                7322,
                7423,
                7424,
                10_920,
                10_921,
                10_922,
                11_007,
                11_008
            ];
            uint256 i;
            for (uint256 h = 122; h <= 11_008; ++h) {
                uint128 bit = h <= 121 + MISS_RELEASE_LIMIT ? 1 : 0;
                _blockStart(0, bit);
                if (h == stops[i]) {
                    _observe(id, mode, h, bit, 0);
                    ++i;
                }
            }
        } else {
            for (uint256 h = 122; h <= 130; ++h) {
                uint128 bit = _missing(mode, h) ? 1 : 0;
                _blockStart(0, bit);
                uint256 top;
                if (h == 128 && mode == 3) top = 100_000_000;
                if (h == 128 && mode == 6) top = 99_999_999;
                if (h == 128 && mode == 7) top = 200_000_000;
                if (h == 129 && (mode == 1 || mode == 5 || mode == 6)) top = 1;
                _observe(id, mode, h, bit, top);
            }
        }
        assertEq(vm.getBlockNumber(), mode == 8 ? 11_008 : 130);
    }

    function _missing(uint256 mode, uint256 h) private pure returns (bool) {
        if (mode == 1) return h <= 128;
        if (mode == 2) return h != 124 && h != 128;
        if (mode == 5) return h >= 123 && h <= 129;
        if (mode == 7) return h >= 125;
        return h >= 126;
    }

    function _observe(
        uint256 id,
        uint256 mode,
        uint256 h,
        uint128 bit,
        uint256 top
    )
        private
    {
        assertEq(vm.getBlockNumber(), h);
        address owner = vm.addr(1);
        if (top != 0) {
            _fund(owner, top);
            vm.prank(owner);
            staking.topUp(id, top);
        }
        IEtnaStaking.Bond memory bond = staking.bondAt(id);
        assertEq(bond.owner, owner);
        assertEq(bond.exitHeight, NO_EXIT);
        assertEq(token.balanceOf(address(staking)), bond.effStake);
        assertEq(_keySeatWord(owner), bytes32(uint256(bond.holdsSeat ? 1 : 0)));
        (bool registered, uint256 keyBond) = staking.bondForKey(owner);
        assertTrue(registered && keyBond == id);
        (bool occupied, uint256 seatBond) = staking.bondInSeat(0);
        assertEq(occupied, bond.holdsSeat);
        if (occupied) assertTrue(seatBond == id && bond.seat == 0);

        uint256[12] memory row;
        row[0] = mode;
        row[1] = h;
        row[2] = bit;
        row[3] = top;
        row[4] = staking.missCount(0);
        row[5] = occupied ? 1 : 0;
        row[6] = bond.effStake;
        row[7] = token.balanceOf(SLASH_SINK);
        IEtnaStaking.SeatMember[] memory members;
        (row[8], row[10], members) = staking.snapshot();
        row[9] = uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
        if (members.length != 0) {
            assertEq(members.length, 1);
            assertEq(members[0].seat, 0);
            assertEq(members[0].ckX, bond.ckX);
            assertEq(members[0].ckPrefix, bond.ckPrefix);
            row[11] = members[0].power;
            assertGt(row[11], 0);
        }
        console2.log(staking.paused() ? "BOND_PAUSED" : "BOND", vm.toString(abi.encode(row)));
    }
}
