// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/src/console2.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

contract RetryTraceTest is EtnaStakingTestBase {
    uint256 private constant MILLI = VP_UNIT / 10;

    uint256 private count;
    uint256 private effective = 2000;
    bool private held = true;
    uint256 private snapshotHeight = 224;
    uint256 private full = 128;

    error PayoutUnavailable(uint256 amount);

    function _config() internal view override returns (IEtnaStaking.Config memory cfg) {
        cfg = super._config();
        cfg.missLimit = 10;
        cfg.missReleaseLimit = 30;
    }

    function _minStake() internal pure override returns (uint256) {
        return 100 * VP_UNIT;
    }

    function test_retry41() external {
        _trace(41);
    }

    function test_retry42() external {
        _trace(42);
    }

    function test_retry43() external {
        _trace(43);
    }

    function test_retry44() external {
        _trace(44);
    }

    function _trace(uint256 mode) private {
        vm.roll(127);
        // Match the four Rust test_key seeds 2..5.
        for (uint256 pk = 3; pk <= 6; ++pk) {
            assertEq(_register(pk, vm.addr(pk), 2000 * MILLI), pk - 3);
        }
        for (uint256 h = 128; h <= 224; ++h) {
            _blockStart(0, 0);
        }
        if (vm.envExists("ETNA_RETRY_STEPS")) {
            uint256[] memory steps = vm.envOr("ETNA_RETRY_STEPS", ",", new uint256[](0));
            require(steps.length % 4 == 0, "incomplete retry step");
            for (uint256 i; i < steps.length; i += 4) {
                if (steps[i] != mode) continue;
                require(steps[i + 2] <= 1 && steps[i + 3] <= 1, "invalid retry flag");
                _step(mode, steps[i + 1], steps[i + 2] != 0, steps[i + 3] != 0);
            }
        } else {
            uint256 lastFailure = mode <= 42 ? 256 : 257;
            uint256 lastMiss = mode % 2 == 1 ? 258 : lastFailure;
            for (uint256 h = 225; h <= 260; ++h) {
                _step(mode, h, h >= 227 && h <= lastMiss, h >= 256 && h <= lastFailure);
            }
        }
        assertEq(vm.getBlockNumber(), 260);
    }

    function _step(uint256 mode, uint256 h, bool missed, bool failed) private {
        uint256 word = uint256(_keySeatWord(vm.addr(6)));
        assertEq(word, held ? 769 : 0);
        uint128 bitmap = missed && word != 0 ? uint128(1) << (word >> 8) : 0;
        if (failed) {
            bytes memory beforeCall = _state();
            _failedStart(bitmap);
            assertEq(_state(), beforeCall, "partial block-start write");
        } else {
            count = bitmap != 0 ? count + 1 : 0;
            if (count != 0 && count % 10 == 0) {
                uint256 penalty = effective / 10;
                effective -= penalty;
                vm.expectCall(
                    address(token), abi.encodeCall(IERC20.transfer, (SLASH_SINK, penalty * MILLI))
                );
            }
            if (count == 30) {
                held = false;
                count = 0;
            }
            _blockStart(0, bitmap);
            snapshotHeight = h;
            if (h >= 256 && full == 128) full = h;
        }
        assertEq(vm.getBlockNumber(), h);
        _observe(mode, h, missed, failed, bitmap);
    }

    // Only the last transfer is mocked. The proxy executes all preceding writes.
    function _failedStart(uint128 bitmap) private {
        uint256 amount = 162 * MILLI;
        bytes memory transfer = abi.encodeCall(IERC20.transfer, (SLASH_SINK, amount));
        bytes memory reason = abi.encodeWithSelector(PayoutUnavailable.selector, amount);
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectCall(address(token), transfer);
        vm.mockCallRevert(address(token), transfer, reason);
        vm.prank(SYSTEM_CALLER);
        (bool ok, bytes memory result) = address(staking)
        .call{ gas: BLOCK_START_GAS }(abi.encodeCall(IEtnaStaking.onBlockStart, (0, bitmap)));
        vm.clearMockedCalls();
        assertFalse(ok);
        assertEq(result, reason);
    }

    function _raw() private view returns (bytes32[258] memory words) {
        for (uint256 i; i < words.length; ++i) {
            words[i] = vm.load(address(staking), bytes32(uint256(T) + (i < 2 ? i : i + 1)));
        }
    }

    function _state() private view returns (bytes memory) {
        // Bond count, all seat-to-bond entries and counters, then the packed
        // occupied, generation and lastFullStoreHeight word at T + 398.
        bytes32[138] memory live;
        for (uint256 i; i < live.length; ++i) {
            live[i] = vm.load(address(staking), bytes32(uint256(T) + 261 + i));
        }
        bytes32[5][4] memory mappings;
        for (uint256 i; i < 4; ++i) {
            address key = vm.addr(i + 3);
            mappings[i][0] = _keySeatWord(key);
            mappings[i][1] = vm.load(address(staking), keccak256(abi.encode(key, uint256(T) + 259)));
            uint256 bond = uint256(keccak256(abi.encode(i, uint256(T) + 260)));
            for (uint256 j; j < 3; ++j) {
                mappings[i][2 + j] = vm.load(address(staking), bytes32(bond + j));
            }
        }
        return abi.encode(
            _raw(), live, mappings, token.balanceOf(address(staking)), token.balanceOf(SLASH_SINK)
        );
    }

    function _verify(bytes32[258] memory words, uint256 packed) private {
        assertEq(_bondCount(), 4);
        assertEq(packed, (full << 176) | (held ? 15 : 7));
        assertEq(token.balanceOf(address(staking)), (6000 + effective) * MILLI);
        assertEq(token.balanceOf(SLASH_SINK), (2000 - effective) * MILLI);

        // The first successful call in the next interval snapshots the post-penalty seats.
        uint256 frozen = full == 128 ? 2000 : held ? effective : 0;
        bytes32[258] memory expected;
        expected[0] = bytes32(snapshotHeight);
        expected[1] = bytes32((6000 + frozen) * MILLI);
        for (uint8 i; i < 4; ++i) {
            address key = vm.addr(i + 3);
            (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(i + 3);
            IEtnaStaking.Bond memory bond = staking.bondAt(i);
            bool seated = i != 3 || held;
            assertEq(bond.owner, key);
            assertEq(bond.ckPrefix, prefix);
            assertEq(bond.ckX, x);
            assertEq(bond.exitHeight, NO_EXIT);
            assertEq(bond.holdsSeat, seated);
            assertEq(bond.seat, seated ? i : 0);
            assertEq(bond.effStake, (i == 3 ? effective : 2000) * MILLI);
            assertEq(staking.missCount(i), i == 3 ? count : 0);
            assertEq(uint256(_keySeatWord(key)), seated ? 1 + 256 * uint256(i) : 0);
            _assertBondForKey(key, true, i, "registered");
            _assertBondInSeat(i, seated, seated ? i : 0, "seat");
            uint256 power = (i == 3 ? frozen : 2000) * MILLI / VP_UNIT;
            if (power != 0) {
                expected[2 + 2 * i] = x;
                expected[3 + 2 * i] = bytes32((power << 8) | prefix);
            }
        }
        assertEq(abi.encode(words), abi.encode(expected), "snapshot words");
    }

    function _observe(
        uint256 mode,
        uint256 h,
        bool missed,
        bool failed,
        uint128 bitmap
    )
        private
    {
        bytes32[258] memory words = _raw();
        uint256 packed = uint256(vm.load(address(staking), bytes32(uint256(T) + 398)));
        _verify(words, packed);
        IEtnaStaking.Bond memory bond = staking.bondAt(3);
        uint256[12] memory row;
        row[0] = mode;
        row[1] = h;
        row[2] = missed ? 1 : 0;
        row[3] = failed ? 1 : 0;
        row[4] = bitmap >> 3;
        row[5] = staking.missCount(3);
        row[6] = bond.effStake / MILLI;
        row[7] = bond.holdsSeat ? 1 : 0;
        row[8] = uint256(words[0]);
        row[9] = uint48(packed >> 176);
        row[10] = uint256(words[1]) / MILLI;
        row[11] = token.balanceOf(SLASH_SINK) / MILLI;
        console2.log(string.concat("RETRY ", vm.toString(abi.encode(row))));
        console2.log(
            string.concat(
                "SNAP ",
                vm.toString(mode),
                " ",
                vm.toString(h),
                failed ? " 0 " : " 1 ",
                vm.toString(row[9]),
                " ",
                vm.toString(T),
                " ",
                vm.toString(abi.encode(words))
            )
        );
    }
}
