// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

contract GenerationTraceTest is EtnaStakingTestBase {
    uint256 private constant MILLI = VP_UNIT / 10;

    uint256 private generation;
    uint256 private full;
    uint256 private count;
    uint256 private effective = 2000;
    uint256 private frozen;

    function _config() internal view override returns (IEtnaStaking.Config memory cfg) {
        cfg = super._config();
        cfg.missLimit = 3;
        cfg.missReleaseLimit = 3;
    }

    function _minStake() internal pure override returns (uint256) {
        return 1000 * MILLI;
    }

    function test_generation1() external {
        _trace(1);
    }

    function test_generation2() external {
        _trace(2);
    }

    function test_generation3() external {
        _trace(3);
    }

    function test_generation4() external {
        _trace(4);
    }

    function _trace(uint256 mode) private {
        vm.roll(120);
        console2.log(string.concat("SLOT ", vm.toString(_trackedSlot())));
        for (uint256 pk = 3; pk <= 6; ++pk) {
            assertEq(_register(pk, vm.addr(pk), (pk == 6 ? 2000 : 2500) * MILLI), pk - 3);
        }
        if (vm.envExists("ETNA_GENERATION_STEPS")) {
            uint256[] memory steps = vm.envOr("ETNA_GENERATION_STEPS", ",", new uint256[](0));
            require(steps.length % 5 == 0, "incomplete generation step");
            for (uint256 i; i < steps.length; i += 5) {
                if (steps[i] == mode) {
                    _step(mode, steps[i + 1], steps[i + 2], steps[i + 3], steps[i + 4]);
                }
            }
        } else {
            uint256 c = mode == 4 ? 127 : 125 + mode;
            for (uint256 h = 121; h <= 132; ++h) {
                // The anchored fallback in case four excludes the tracked seat.
                uint256 bitmap = h == c - 1 || h == c || (mode != 4 && h == c + 4) ? 8 : 0;
                uint256 deposit = h == c ? 1000 : h == c + 1 ? 500 : 0;
                _step(mode, h, h > c ? 1 : 0, bitmap, deposit);
            }
        }
        assertEq(vm.getBlockNumber(), 132);
    }

    function _step(
        uint256 mode,
        uint256 h,
        uint256 gen,
        uint256 bitmap,
        uint256 deposit
    )
        private
    {
        require(gen <= 1 && (bitmap == 0 || bitmap == 8), "invalid generation or bitmap");
        require(deposit == 0 || deposit == 500 || deposit == 1000, "invalid deposit");
        _blockStart(uint48(gen), uint128(bitmap));
        assertEq(vm.getBlockNumber(), h);

        // The first recovery call has an empty LastCommit. A full store captures
        // the stake before this block's user transaction, even at H128.
        count = bitmap == 0 ? 0 : count + 1;
        if (h == 121 || h == 128 || generation != gen) {
            full = h;
            frozen = effective;
        }
        generation = gen;
        if (deposit != 0) {
            address owner = vm.addr(6);
            _fund(owner, deposit * MILLI);
            vm.prank(owner);
            staking.topUp(3, deposit * MILLI);
            effective += deposit;
            assertEq(token.balanceOf(owner), 0);
        }
        _observe(mode, h, bitmap, deposit);
    }

    function _checkedWords(uint256 h) private returns (bytes32[258] memory words) {
        assertEq(_bondCount(), 4);
        assertEq(token.balanceOf(address(staking)), (7500 + effective) * MILLI);
        assertEq(token.balanceOf(SLASH_SINK), 0);
        // T+398 packs occupied, lastGeneration and lastFullStoreHeight.
        uint256 packed = uint256(vm.load(address(staking), bytes32(uint256(T) + 398)));
        assertEq(packed, (full << 176) | (generation << 128) | 15);

        bytes32[258] memory expected;
        expected[0] = bytes32(h);
        expected[1] = bytes32((7500 + frozen) * MILLI);
        for (uint8 i; i < 4; ++i) {
            address key = vm.addr(i + 3);
            (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(i + 3);
            IEtnaStaking.Bond memory bond = staking.bondAt(i);
            assertEq(bond.owner, key);
            assertEq(bond.ckPrefix, prefix);
            assertEq(bond.ckX, x);
            assertEq(bond.exitHeight, NO_EXIT);
            assertTrue(bond.holdsSeat);
            assertEq(bond.seat, i);
            assertEq(bond.effStake, (i == 3 ? effective : 2500) * MILLI);
            assertEq(staking.missCount(i), i == 3 ? count : 0);
            assertEq(uint256(_keySeatWord(key)), 1 + 256 * uint256(i));
            _assertBondForKey(key, true, i, "registered");
            _assertBondInSeat(i, true, i, "seat");
            uint256 power = (i == 3 ? frozen : 2500) * MILLI / VP_UNIT;
            expected[2 + 2 * i] = x;
            expected[3 + 2 * i] = bytes32((power << 8) | prefix);
        }
        for (uint256 i; i < words.length; ++i) {
            words[i] = vm.load(address(staking), bytes32(uint256(T) + (i < 2 ? i : i + 1)));
        }
        assertEq(abi.encode(words), abi.encode(expected), "snapshot words");
    }

    // STOR-B-21. Export the mapping location independently of the Rust client.
    function _trackedSlot() private returns (bytes32) {
        return keccak256(abi.encode(vm.addr(6), uint256(T) + 2));
    }

    function _observe(uint256 mode, uint256 h, uint256 bitmap, uint256 deposit) private {
        bytes32[258] memory words = _checkedWords(h);
        IEtnaStaking.Bond memory bond = staking.bondAt(3);
        uint256[13] memory row;
        row[0] = mode;
        row[1] = h;
        row[2] = _lastGeneration();
        row[3] = bitmap;
        row[4] = deposit;
        row[5] = staking.missCount(3);
        row[6] = bond.effStake / MILLI;
        row[7] = bond.holdsSeat ? 1 : 0;
        row[8] = uint256(words[0]);
        row[9] = uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
        row[10] = uint256(words[1]) / MILLI;
        row[11] = token.balanceOf(SLASH_SINK) / MILLI;
        row[12] = uint256(vm.load(address(staking), _trackedSlot()));
        assertEq(row[12], 769);
        console2.log(string.concat("GENERATION ", vm.toString(abi.encode(row))));
        console2.log(
            string.concat(
                "SNAP ",
                vm.toString(mode),
                " ",
                vm.toString(h),
                " 1 ",
                vm.toString(row[9]),
                " ",
                vm.toString(T),
                " ",
                vm.toString(abi.encode(words))
            )
        );
    }
}
