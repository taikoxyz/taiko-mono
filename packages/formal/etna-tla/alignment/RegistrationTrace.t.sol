// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// Local L2 state only. L1 landings, authorization, power checks, message
/// delivery and any rollback of a covering landing are external assumptions.
contract RegistrationTraceTest is EtnaStakingTestBase {
    uint256 private constant R = 1_760_100_000;
    uint256 private constant UNIT = MIN_STAKE / 10;
    bytes32 private constant INCIDENT = keccak256("registration");

    struct Plan {
        uint256 mode;
        uint256 keep;
        uint256 deadline;
        uint256 bps;
    }

    function test_registration1() external {
        _run(0, Plan(2, 0, R - 1, 1000));
    }

    function test_registration2() external {
        _run(4, Plan(3, 1, R, 10_000));
    }

    function _run(uint256 i, Plan memory p) private {
        if (vm.envExists("ETNA_REGISTRATIONS")) {
            uint256[] memory inputs = vm.envOr("ETNA_REGISTRATIONS", ",", new uint256[](0));
            require(inputs.length == 8, "missing plans");
            p = Plan(inputs[i], inputs[i + 1], inputs[i + 2], inputs[i + 3]);
        }
        require(p.keep <= 1 && (p.keep == 1 || p.deadline < R), "DAO recovery gate");
        IEtnaStaking.Config memory cfg = _config();
        cfg.forfeitBps = p.bps;
        staking = _deploy(cfg);
        vm.roll(99);
        vm.warp(R - 7202);
        for (uint256 k = 1; k <= 4; ++k) {
            assertEq(_register(k, vm.addr(k), MIN_STAKE), k - 1);
        }
        vm.warp(R - 7200);
        _blockStart(0, 0);
        if (p.keep == 1) assertEq(_register(5, vm.addr(5), MIN_STAKE), 4);
        _sample(p, 1);
        uint256 checkpoint = vm.snapshotState();

        vm.warp(R - 3600);
        _blockStart(0, 0);
        if (p.keep == 0) assertEq(_register(5, vm.addr(5), MIN_STAKE), 4);
        // Assume the DAO verified key 5 and id 4 at a landing of 100 if
        // retained, or of 101 if the covering landing is later voided.
        _sample(p, 2);
        vm.warp(R - 1200);
        _blockStart(0, 0);
        _deliver(p.deadline);
        _sample(p, 3);

        // Only restore local state at c. The new generation starts at c+1.
        assertTrue(vm.revertToStateAndDelete(checkpoint));
        vm.roll(100);
        vm.warp(R - 7200);
        _sample(p, 4);
        vm.warp(R);
        _blockStart(1, 0);
        assertEq(vm.getBlockTimestamp(), R);
        if (p.keep == 1) _deliver(p.deadline);
        _sample(p, 5);
        uint256 id = _register(6, vm.addr(6), MIN_STAKE);
        assertEq(_lookup(6), id + 1);
        _sample(p, 6);
    }

    function _deliver(uint256 deadline) private {
        assertEq(_lookup(5), 5);
        vm.prank(STAKING_OWNER);
        staking.forfeit(4, INCIDENT, deadline);
    }

    // Encode id+1 so absence remains distinguishable from id zero.
    function _lookup(uint256 k) private returns (uint256) {
        address key = vm.addr(k);
        (bool found, uint256 id) = staking.bondForKey(key);
        if (!found) {
            assertEq(id, 0);
            assertEq(_keySeatWord(key), bytes32(0));
            return 0;
        }
        IEtnaStaking.Bond memory b = staking.bondAt(id);
        (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(k);
        assertEq(b.owner, key);
        assertEq(b.ckPrefix, prefix);
        assertEq(b.ckX, x);
        assertEq(b.holdsSeat, !_forfeited(id));
        assertEq(b.exitHeight == NO_EXIT, b.holdsSeat);
        assertEq(uint256(_keySeatWord(key)), b.holdsSeat ? 1 + 256 * uint256(b.seat) : 0);
        if (b.holdsSeat) _assertBondInSeat(b.seat, true, id, "key seat");
        return id + 1;
    }

    function _sample(Plan memory p, uint256 step) private {
        for (uint256 k = 1; k <= 4; ++k) {
            assertEq(_lookup(k), k);
            _assertBondInSeat(uint8(k - 1), true, k - 1, "prefix");
            assertEq(staking.bondAt(k - 1).effStake, MIN_STAKE);
            assertFalse(_forfeited(k - 1));
        }
        uint256[16] memory row;
        row[0] = p.mode;
        row[1] = step;
        row[2] = p.keep;
        row[3] = p.deadline;
        row[4] = staking.forfeitBps();
        row[5] = vm.getBlockNumber();
        row[6] = _lastGeneration();
        row[7] = _bondCount();
        row[8] = _lookup(5);
        row[9] = _lookup(6);
        (bool occupied, uint256 id) = staking.bondInSeat(4);
        row[10] = occupied ? id + 1 : 0;
        row[11] = _forfeited(4) ? 1 : 0;
        IEtnaStaking.Bond memory target = staking.bondAt(4);
        row[12] = target.exitHeight == NO_EXIT ? 0 : target.exitHeight;
        row[13] = target.effStake / UNIT;
        row[14] = token.balanceOf(SLASH_SINK) / UNIT;
        row[15] = token.balanceOf(address(staking)) / UNIT;
        assertEq(target.effStake, row[13] * UNIT);
        assertEq(token.balanceOf(SLASH_SINK), row[14] * UNIT);
        assertEq(token.balanceOf(address(staking)), row[15] * UNIT);
        assertEq(token.totalSupply(), (row[14] + row[15]) * UNIT);
        if (row[7] == 4) {
            IEtnaStaking.Bond memory absent;
            assertEq(abi.encode(target), abi.encode(absent));
        }
        if (row[9] != 0) {
            assertEq(staking.bondAt(row[9] - 1).effStake, MIN_STAKE);
            assertFalse(_forfeited(row[9] - 1));
        }
        console2.log("REGISTRATION", vm.toString(abi.encode(row)));
    }
}
