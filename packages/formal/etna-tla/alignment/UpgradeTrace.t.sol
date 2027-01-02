// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EtnaLandTestBase } from "test/layer1/etna/EtnaLandTestBase.sol";

contract UpgradeTraceTest is EtnaLandTestBase {
    uint256 private constant NOW = 1_760_000_780;
    uint256 private constant CANCEL = 10_000;

    // Each call supplies the L1 time offset, operation, ruleset and schedule time offset.
    function test_upgrade1() external {
        _trace(1, [uint256(0), 1, 1, 7224], [uint256(24), 1, 1, CANCEL]);
    }

    function test_upgrade2() external {
        _trace(2, [uint256(0), 1, 1, 7224], [uint256(12), 1, 1, CANCEL]);
    }

    function test_upgrade3() external {
        _trace(3, [uint256(0), 2, 0, 7224], [uint256(24), 2, 0, 0]);
    }

    function test_upgrade4() external {
        _trace(4, [uint256(0), 2, 0, 7224], [uint256(12), 2, 0, 0]);
    }

    function test_upgrade5() external {
        _trace(5, [uint256(0), 2, 0, 7224], [uint256(12), 2, 0, 7226]);
    }

    function test_upgrade6() external {
        _trace(6, [uint256(0), 1, 1, 7199], [uint256(24), 3, 0, 7224]);
    }

    function test_upgrade7() external {
        _trace(7, [uint256(24), 2, 0, 7224], [uint256(24), 2, 0, 0]);
    }

    function test_upgrade8() external {
        _trace(8, [uint256(0), 2, 0, 7224], [uint256(12), 1, 1, 7226]);
    }

    function test_upgrade9() external {
        _trace(9, [uint256(0), 1, 1, 7224], [uint256(12), 1, 1, 7226]);
    }

    function test_upgrade10() external {
        _trace(10, [uint256(0), 1, 1, 7224], [uint256(12), 1, 2, 7224]);
    }

    function _trace(
        uint256 mode,
        uint256[4] memory first,
        uint256[4] memory second
    )
        private
    {
        assertEq(_generationRecord(0).maxAnchorAge, 7200);
        assertEq(_inboxWord(RULES_SCHEDULE_SLOT), bytes32(0));
        if (!vm.envExists("ETNA_UPGRADE_STEPS")) {
            _step(mode, 1, first);
            _step(mode, 2, second);
            return;
        }
        uint256[] memory steps = vm.envUint("ETNA_UPGRADE_STEPS", ",");
        require(steps.length % 6 == 0, "incomplete upgrade step");
        uint256 n;
        for (uint256 i; i < steps.length; i += 6) {
            if (steps[i] != mode) continue;
            ++n;
            require(steps[i + 1] == n && n <= 2, "unexpected upgrade step");
            _step(mode, n, [steps[i + 2], steps[i + 3], steps[i + 4], steps[i + 5]]);
        }
        require(n == 2, "missing upgrade step");
    }

    function _time(uint256 offset) private pure returns (uint48) {
        if (offset == 0) return 0;
        if (offset == CANCEL) return type(uint48).max;
        require(NOW + offset < type(uint48).max, "schedule time overflow");
        return uint48(NOW + offset);
    }

    function _offset(uint48 timestamp) private pure returns (uint256) {
        if (timestamp == 0) return 0;
        if (timestamp == type(uint48).max) return CANCEL;
        return timestamp - NOW;
    }

    function _schedule(uint256 kind, uint256 rule, uint48 time) private returns (uint256) {
        bytes memory callData;
        if (kind == 1) {
            require(rule <= type(uint48).max, "ruleset overflow");
            callData = abi.encodeCall(IEtnaInbox.scheduleRules, (0, uint48(rule), time));
        } else {
            require((kind == 2 || kind == 3) && rule == 0, "invalid stop input");
            callData = abi.encodeCall(IEtnaInbox.scheduleStop, (kind == 3 ? 1 : 0, time));
        }
        (bool ok, bytes memory result) = inboxProxy.call(callData);
        if (ok) return 1;
        require(result.length == 4, "unexpected schedule revert");
        bytes4 reason = bytes4(result);
        if (reason == EtnaInbox.RulesLocked.selector) return 2;
        if (reason == EtnaInbox.StopLocked.selector) return 3;
        if (reason == EtnaInbox.InvalidScheduleTime.selector) return 4;
        if (reason == EtnaInbox.GenerationMismatch.selector) return 5;
        revert("unexpected schedule error");
    }

    function _step(uint256 mode, uint256 step, uint256[4] memory input) private {
        vm.roll(65 + input[0] / 12);
        vm.warp(NOW + input[0]);
        bytes32 before = _inboxWord(RULES_SCHEDULE_SLOT);
        uint256 status = _schedule(input[1], input[2], _time(input[3]));
        uint256 word = uint256(_inboxWord(RULES_SCHEDULE_SLOT));
        if (status != 1) assertEq(word, uint256(before));
        uint256[12] memory row;
        row[0] = mode;
        row[1] = step;
        row[2] = vm.getBlockTimestamp() - NOW;
        row[3] = input[1];
        row[4] = input[2];
        row[5] = input[3];
        row[6] = status;
        row[7] = uint48(word);
        row[8] = uint48(word >> 48);
        row[9] = _offset(uint48(word >> 96));
        row[10] = _offset(uint48(word >> 144));
        row[11] = word;
        console2.log(string.concat("UPGRADE ", vm.toString(abi.encode(row))));
    }
}
