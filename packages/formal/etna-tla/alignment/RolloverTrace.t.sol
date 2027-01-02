// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

contract RolloverTraceTest is EtnaStakingTestBase {
    function _minStake() internal pure override returns (uint256) {
        return VP_UNIT;
    }

    function test_rollover0() external {
        _trace(0);
    }

    function test_rollover1() external {
        _trace(1);
    }

    function test_rollover2() external {
        _trace(2);
    }

    function test_rollover3() external {
        _trace(3);
    }

    function test_rollover4() external {
        _trace(4);
    }

    // Retake an empty seat without changing the rounded voting power.
    function _retake(uint256 id) private {
        assertFalse(staking.bondAt(id).holdsSeat);
        address owner = vm.addr(id + 2);
        _fund(owner, 1);
        vm.prank(owner);
        staking.topUp(id, 1);
        assertTrue(staking.bondAt(id).holdsSeat);
    }

    function _lastHeight() internal pure virtual returns (uint256) {
        return 131;
    }

    function _trace(uint256 mode) private {
        vm.roll(123);
        // Bonds A, B and C match test_key(1), test_key(2) and test_key(3).
        for (uint256 id; id < 3; ++id) {
            assertEq(_register(id + 2, vm.addr(id + 2), (id == 2 ? 2 : 1) * VP_UNIT), id);
        }
        for (uint256 h = 124; h <= 126; ++h) {
            _blockStart(0, 0);
            if (h == 126) {
                // Change live seats after the block-start call. The frozen
                // records still show all three bonds at the checkpoint.
                vm.prank(STAKING_OWNER);
                staking.setMinStake(3 * VP_UNIT);
                vm.prank(STAKING_OWNER);
                staking.setMinStake(VP_UNIT);
                if (mode != 0 && mode != 3) {
                    _retake(mode == 1 ? 1 : 0);
                    _retake(2);
                }
            }
            _observe(mode, 0, h);
        }

        uint256 checkpoint = vm.snapshotState();
        for (uint256 h = 127; h <= 129; ++h) {
            _blockStart(0, 0);
            if (h == 127) {
                for (uint256 id; id < 3; ++id) {
                    if (!staking.bondAt(id).holdsSeat) _retake(id);
                }
            }
            _observe(mode, 0, h);
        }

        assertTrue(vm.revertToStateAndDelete(checkpoint));
        vm.roll(126);
        for (uint256 h = 127; h <= _lastHeight(); ++h) {
            _blockStart(1, 0);
            // Both the generation change and the absolute boundary require
            // a full store. Transactions at 127 first affect the latter.
            if (h == 127 && mode == 3) {
                _retake(1);
                _retake(2);
            } else if (h == 127 && mode == 4) {
                _requestExit(0);
                _retake(1);
            }
            _observe(mode, 1, h);
        }
    }

    function _seat(bytes32[258] memory words, uint256 seat, uint256 id) private {
        (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(id + 2);
        uint256 power = id == 2 ? 2 : 1;
        words[2 + 2 * seat] = x;
        words[3 + 2 * seat] = bytes32((power << 8) | prefix);
    }

    function _observe(uint256 mode, uint256 gen, uint256 h) private {
        assertEq(vm.getBlockNumber(), h);
        uint256 packed = uint256(vm.load(address(staking), bytes32(uint256(T) + 398)));
        uint256 full = uint48(packed >> 176);
        assertEq(uint48(packed >> 128), gen);
        assertEq(full, h >= 128 ? 128 : gen == 0 ? 124 : 127);

        // Compare all 128 stored seats at every height, including empty
        // seats and blocks that refresh only snapshotHeight.
        bytes32[258] memory expected;
        expected[0] = bytes32(h);
        if (gen == 0) {
            expected[1] = bytes32(4 * VP_UNIT + (h >= 128 ? 3 : 0));
            if (h < 128 || mode == 0 || mode == 3) {
                for (uint256 i; i < 3; ++i) {
                    _seat(expected, i, i);
                }
            } else {
                _seat(expected, 0, mode == 1 ? 1 : 0);
                _seat(expected, 1, 2);
                _seat(expected, 2, mode == 1 ? 0 : 1);
            }
        } else if (mode != 0 && (mode != 3 || h >= 128)) {
            expected[1] = bytes32(3 * VP_UNIT + 2);
            _seat(expected, 0, mode == 2 || (mode == 4 && h == 127) ? 0 : 1);
            _seat(expected, 1, 2);
        }
        bytes32[258] memory words;
        for (uint256 i; i < words.length; ++i) {
            words[i] = vm.load(address(staking), bytes32(uint256(T) + (i < 2 ? i : i + 1)));
        }
        assertEq(abi.encode(words), abi.encode(expected), "snapshot words");
        console2.log(
            string.concat(
                gen == 0 ? "G0 " : "G1 ",
                vm.toString(mode),
                " ",
                vm.toString(h),
                " 1 ",
                vm.toString(full),
                " ",
                vm.toString(T),
                " ",
                vm.toString(abi.encode(words))
            )
        );
    }
}

// The interrupted app needs the next block to confirm the replayed votes.
contract RecoveryStoreTest is RolloverTraceTest {
    function _lastHeight() internal pure override returns (uint256) {
        return 132;
    }
}
