// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";

contract SnapshotTraceTest is EtnaStakingTestBase {
    function test_snapshot7() external {
        _trace(7);
    }

    function test_snapshot8() external {
        _trace(8);
    }

    function test_snapshot9() external {
        _trace(9);
    }

    function test_snapshot10() external {
        _trace(10);
    }

    function _minStake() internal pure override returns (uint256) {
        return VP_UNIT;
    }

    function _schedule(uint256 mode) private view returns (bool[12] memory success) {
        if (!vm.envExists("ETNA_SNAPSHOT_STEPS")) {
            for (uint256 i; i < success.length; ++i) {
                success[i] = true;
            }
            success[1] = mode == 7;
            success[2] = mode != 9;
            success[3] = mode != 10;
            return success;
        }
        uint256[] memory steps = vm.envOr("ETNA_SNAPSHOT_STEPS", ",", new uint256[](0));
        require(steps.length % 3 == 0, "incomplete snapshot step");
        uint256 count;
        for (uint256 i; i < steps.length; i += 3) {
            if (steps[i] != mode) continue;
            require(steps[i + 1] == 127 + count && steps[i + 2] <= 1, "invalid snapshot step");
            success[count++] = steps[i + 2] == 1;
        }
        require(count == success.length, "missing snapshot steps");
    }

    function _stake(uint256 seed, uint256 power) private returns (uint256) {
        // Match the Rust fixture's test_key(seed).
        return _register(seed + 1, vm.addr(seed + 1), power * VP_UNIT);
    }

    function _trace(uint256 mode) private {
        bool[12] memory success = _schedule(mode);
        vm.roll(123);
        uint256 first = _stake(11, 5);
        uint256 second = _stake(12, 7);
        _blockStart(0, 0);
        assertEq(_lastFullStoreHeight(), 124);
        _blockStart(0, 0);
        _observe(mode, 125, true);
        _blockStart(0, 0);
        _observe(mode, 126, true);
        for (uint256 height = 127; height <= 138; ++height) {
            // A failed system call is modeled by skipping it, preserving the prior storage.
            bool called = success[height - 127];
            if (called) _blockStart(0, 0);
            else vm.roll(height);
            if (height == 127) {
                _requestExit(first);
                _requestExit(second);
                _stake(13, 4);
                _stake(14, 6);
            }
            if (height == 128) _stake(15, 8);
            _observe(mode, height, called);
        }

        // A late retry must leave the next absolute boundary at 256.
        uint256 last = _lastFullStoreHeight();
        for (uint256 height = 139; height <= 255; ++height) {
            _blockStart(0, 0);
            assertEq(_lastFullStoreHeight(), last);
        }
        _blockStart(0, 0);
        assertEq(_lastFullStoreHeight(), 256);
    }

    function _lastFullStoreHeight() private view returns (uint48) {
        // Packed after occupied (uint128) and lastGeneration (uint48).
        return uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
    }

    function _observe(uint256 mode, uint256 height, bool called) private view {
        assertEq(vm.getBlockNumber(), height);
        // Match etna-core's snapshot_slots(), skipping the keySeat mapping at T + 2.
        bytes32[258] memory words;
        for (uint256 i; i < words.length; ++i) {
            words[i] = vm.load(address(staking), bytes32(uint256(T) + (i < 2 ? i : i + 1)));
        }
        console2.log(
            string.concat(
                "SNAP ",
                vm.toString(mode),
                " ",
                vm.toString(height),
                called ? " 1 " : " 0 ",
                vm.toString(_lastFullStoreHeight()),
                " ",
                vm.toString(T),
                " ",
                vm.toString(abi.encode(words))
            )
        );
    }
}
