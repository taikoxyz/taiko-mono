// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaLandTestBase } from "./EtnaLandTestBase.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";

/// @title EtnaInboxRulesScheduleTest
/// @notice The rules schedule in slot 293. M is `maxAnchorAge`.
contract EtnaInboxRulesScheduleTest is EtnaLandTestBase {
    uint256 private constant _NOW = 1_000_000;
    uint256 private constant _M = MAX_ANCHOR_AGE;
    uint48 private constant _MAX = type(uint48).max;

    /// @dev The generation the helpers' schedule calls are authorized for.
    uint48 private _g;

    function setUp() public override {
        super.setUp();
        vm.warp(_NOW);
    }

    // ---------------------------------------------------------------
    // scheduleRules
    // ---------------------------------------------------------------

    function test_scheduleRules_SchedulesTheNextRuleset() external {
        _expectScheduleRulesRevert(1, _NOW + _M - 1, IEtnaInbox.InvalidScheduleTime.selector);
        _scheduleRules(1, _NOW + _M, [uint256(0), 1, _NOW + _M, 0]);
    }

    /// @dev 2^48 - 1 cancels; a cancelled number is never reused.
    function test_scheduleRules_ReschedulesCancelsAndReplaces() external {
        uint256 t = _NOW + _M + 100;
        _plant([uint256(0), 1, t, 0]);
        _scheduleRules(1, t + 3600, [uint256(0), 1, t + 3600, 0]);
        _scheduleRules(1, _MAX, [uint256(0), 1, _MAX, 0]);
        _scheduleRules(2, t, [uint256(0), 2, t, 0]);
        _scheduleRules(2, _MAX, [uint256(0), 2, _MAX, 0]);
        _expectScheduleRulesRevert(1, _NOW + _M, IEtnaInbox.InvalidRules.selector);
        _scheduleRules(3, _NOW + _M, [uint256(0), 3, _NOW + _M, 0]);
    }

    function test_scheduleRules_RevertWhen_PendingRulesetIsLockedOrNumberSkips() external {
        _plant([uint256(0), 1, _NOW + _M, 0]);
        _expectScheduleRulesRevert(1, _NOW + _M + 3600, IEtnaInbox.RulesLocked.selector);
        _plant([uint256(0), 1, _NOW + 1, 0]);
        _expectScheduleRulesRevert(2, _NOW + _M, IEtnaInbox.RulesLocked.selector);

        _plant([uint256(0), 1, _NOW + _M + 1, 0]);
        _expectScheduleRulesRevert(5, _NOW + _M, IEtnaInbox.InvalidRules.selector);
    }

    /// @dev A call that fails after the promotion keeps nothing.
    function test_scheduleRules_PromotesDueRulesetFirst() external {
        _plant([uint256(0), 1, _NOW, 0]);
        _expectScheduleRulesRevert(0, _NOW + _M, IEtnaInbox.InvalidRules.selector);
        _scheduleRules(2, _NOW + _M, [uint256(1), 2, _NOW + _M, 0]);
    }

    function test_scheduleRules_RevertWhen_NextRulesetWouldOverflow() external {
        _plant([uint256(0), _MAX, _MAX, 0]);
        _expectScheduleRulesRevert(0, _NOW + _M, IEtnaInbox.InvalidRules.selector);
    }

    // ---------------------------------------------------------------
    // scheduleStop
    // ---------------------------------------------------------------

    function test_scheduleStop_anyTime() external {
        _plant([uint256(1), 2, _MAX, 0]);
        _expectScheduleStopRevert(_NOW + _M - 1, IEtnaInbox.InvalidStop.selector);
        _expectScheduleStopRevert(1, IEtnaInbox.InvalidStop.selector);
        _scheduleStop(0, [uint256(1), 2, _MAX, 0]);

        uint256[4] memory times = [_NOW + _M, _NOW + _M + 1, _NOW + _M + 7, _MAX];
        for (uint256 i; i < times.length; ++i) {
            _plant([uint256(1), 2, _MAX, 0]);
            _scheduleStop(times[i], [uint256(1), 2, _MAX, times[i]]);
        }
    }

    function test_scheduleStop_MovesAndCancels() external {
        uint256 stop = _NOW + _M + 100;
        _plant([uint256(0), 0, 0, stop]);
        _scheduleStop(stop + 3600, [uint256(0), 0, 0, stop + 3600]);
        _scheduleStop(0, [uint256(0), 0, 0, 0]);
    }

    function test_scheduleStop_RevertWhen_StopIsLocked() external {
        _plant([uint256(0), 0, 0, _NOW + _M]);
        _expectScheduleStopRevert(0, IEtnaInbox.StopLocked.selector);
        _plant([uint256(0), 0, 0, _NOW]);
        _expectScheduleStopRevert(_NOW + _M + 100, IEtnaInbox.StopLocked.selector);
    }

    function test_scheduleStop_CancelsOneSecondBeforeTheLock() external {
        _plant([uint256(0), 0, 0, _NOW + _M + 1]);
        _scheduleStop(0, [uint256(0), 0, 0, 0]);
    }

    // ---------------------------------------------------------------
    // Callers
    // ---------------------------------------------------------------

    function test_schedule_RevertWhen_NotOwnerOrNotInitialized() external {
        vm.startPrank(Bob);
        vm.expectRevert("Ownable: caller is not the owner");
        _inbox().scheduleRules(0, 1, uint48(_NOW + _M));
        vm.expectRevert("Ownable: caller is not the owner");
        _inbox().scheduleStop(0, uint48(_NOW + _M));
        vm.stopPrank();

        _deployFreshInbox(false);
        _inbox().upgradeTo(address(inboxImpl));
        vm.expectRevert(IEtnaInbox.NotInitialized.selector);
        _inbox().scheduleRules(0, 1, uint48(_NOW + _M));
        vm.expectRevert(IEtnaInbox.NotInitialized.selector);
        _inbox().scheduleStop(0, uint48(_NOW + _M));
    }

    /// @dev The generation is checked before the schedule, so a locked ruleset still
    /// reports the mismatch.
    function test_schedule_RevertWhen_AuthorizedForAnEarlierGeneration() external {
        _recover(0, [uint256(0), 0, 0, 0]);
        _expectScheduleRulesRevert(1, _NOW + _M, IEtnaInbox.GenerationMismatch.selector);
        _expectScheduleStopRevert(_NOW + _M, IEtnaInbox.GenerationMismatch.selector);
        _plant([uint256(0), 1, _NOW + 1, 0]);
        _expectScheduleRulesRevert(1, _NOW + _M, IEtnaInbox.GenerationMismatch.selector);

        _g = 2;
        _expectScheduleRulesRevert(1, _NOW + _M, IEtnaInbox.GenerationMismatch.selector);
        _expectScheduleStopRevert(_NOW + _M, IEtnaInbox.GenerationMismatch.selector);
    }

    /// @dev The stop is far ahead, so only the generation rejects the cancellation.
    function test_scheduleStop_RevertWhen_CancellationIsForAnEarlierGeneration() external {
        _plant([uint256(0), 0, 0, _NOW + 10 * _M]);
        _inbox().recover(0, 0, 0, _NOW, 0);
        _plant([uint256(0), 0, 0, _NOW + 10 * _M]);
        _expectScheduleStopRevert(0, IEtnaInbox.GenerationMismatch.selector);
        _expectScheduleRulesRevert(0, _MAX, IEtnaInbox.GenerationMismatch.selector);
    }

    function test_schedule_AuthorizedForTheCurrentGeneration() external {
        _recover(0, [uint256(0), 0, 0, 0]);
        _g = 1;
        _scheduleRules(1, _NOW + _M, [uint256(0), 1, _NOW + _M, 0]);
        _scheduleStop(_NOW + _M + 1, [uint256(0), 1, _NOW + _M, _NOW + _M + 1]);
        _scheduleStop(0, [uint256(0), 1, _NOW + _M, 0]);
    }

    // ---------------------------------------------------------------
    // maxAnchorAge from the generation record
    // ---------------------------------------------------------------

    function test_schedule_KeepsTheGenerationRecordMaxAnchorAgeAfterSlot282IsRewritten() external {
        // Longer: the record's M admits what 3M would refuse.
        _rewriteSlot282(3 * _M);
        _scheduleRules(1, _NOW + _M, [uint256(0), 1, _NOW + _M, 0]);
        _expectScheduleStopRevert(_NOW + _M - 1, IEtnaInbox.InvalidStop.selector);
        _scheduleStop(_NOW + _M, [uint256(0), 1, _NOW + _M, _NOW + _M]);

        // Shorter: the record's M refuses what 1152 s would admit, and still locks.
        _rewriteSlot282(1152);
        _plant([uint256(0), 0, 0, 0]);
        _expectScheduleStopRevert(_NOW + 1152, IEtnaInbox.InvalidStop.selector);
        _expectScheduleRulesRevert(1, _NOW + 1152, IEtnaInbox.InvalidScheduleTime.selector);
        _plant([uint256(0), 1, _NOW + _M, 0]);
        _expectScheduleRulesRevert(1, _NOW + _M + 3600, IEtnaInbox.RulesLocked.selector);
        _plant([uint256(0), 0, 0, _NOW + _M]);
        _expectScheduleStopRevert(0, IEtnaInbox.StopLocked.selector);

        assertEq(_inbox().generations(0).maxAnchorAge, _M, "record keeps its maxAnchorAge");
        assertEq(_inbox().maxAnchorAge(), 1152, "slot 282 holds the rewrite");
    }

    function test_recover_CopiesTheRewrittenSlot282ForTheNextGeneration() external {
        uint256 m1 = 3 * _M;
        _rewriteSlot282(m1);
        _scheduleStop(_NOW + _M, [uint256(0), 0, 0, _NOW + _M]);

        _recover(0, [uint256(0), 0, 0, 0]);
        _g = 1;
        assertEq(_inbox().generations(1).maxAnchorAge, m1, "generations(1) maxAnchorAge");
        assertEq(
            _inboxWord(_generationSlot(1) + 4),
            _inboxWord(MAX_ANCHOR_AGE_SLOT),
            "generations(1) word 5 is slot 282 at the recovery"
        );
        assertEq(
            uint256(_inboxWord(_generationSlot(0) + 4)),
            MAX_ANCHOR_AGE,
            "generations(0) keeps the word of the start write"
        );
        _expectScheduleStopRevert(_NOW + m1 - 1, IEtnaInbox.InvalidStop.selector);
        _scheduleStop(_NOW + m1, [uint256(0), 0, 0, _NOW + m1]);

        _rewriteSlot282(_M);
        assertEq(
            uint256(_inboxWord(_generationSlot(1) + 4)),
            m1,
            "generations(1) keeps the word of the recovery"
        );
        _plant([uint256(0), 0, 0, 0]);
        _expectScheduleStopRevert(_NOW + _M, IEtnaInbox.InvalidStop.selector);
        _scheduleRules(1, _NOW + m1, [uint256(0), 1, _NOW + m1, 0]);
    }

    // ---------------------------------------------------------------
    // recover
    // ---------------------------------------------------------------

    function test_recover_ClearsTheStopAndKeepsThePendingRuleset() external {
        uint256 t = _NOW + 3600;
        _plant([uint256(1), 2, t, _NOW + 60]);
        _recover(0, [uint256(1), 2, t, 0]);
    }

    function test_recover_InstallsTheNextRuleset() external {
        _plant([uint256(1), 2, _NOW + 3600, _NOW + 60]);
        _recover(3, [uint256(3), 3, 0, 0]);
    }

    function test_recover_RevertWhen_RulesIsNotNextPlusOne() external {
        _plant([uint256(1), 2, _NOW + 3600, 0]);
        _expectRecoverRevert(2);
        _expectRecoverRevert(4);
        _plant([uint256(0), _MAX, _MAX, 0]);
        _expectRecoverRevert(_MAX);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev The packed slot 293 word of `_s` = (activeRules, nextRules, rulesTime, stopTime).
    function _pack(uint256[4] memory _s) private pure returns (uint256) {
        return _s[0] | _s[1] << 48 | _s[2] << 96 | _s[3] << 144;
    }

    function _plant(uint256[4] memory _s) private {
        _storeInboxWord(RULES_SCHEDULE_SLOT, bytes32(_pack(_s)));
    }

    function _assertSchedule(uint256[4] memory _s) private view {
        IEtnaInbox.RulesSchedule memory schedule = _inbox().rulesSchedule();
        assertEq(schedule.activeRules, _s[0], "activeRules");
        assertEq(schedule.nextRules, _s[1], "nextRules");
        assertEq(schedule.rulesTime, _s[2], "rulesTime");
        assertEq(schedule.stopTime, _s[3], "stopTime");
        assertEq(uint256(_inboxWord(RULES_SCHEDULE_SLOT)), _pack(_s), "slot 293");
    }

    function _scheduleRules(
        uint48 _rules,
        uint256 _time,
        uint256[4] memory _expected
    )
        private
    {
        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.RulesScheduleUpdated(_pack(_expected));
        _inbox().scheduleRules(_g, _rules, uint48(_time));
        _assertSchedule(_expected);
    }

    function _scheduleStop(uint256 _time, uint256[4] memory _expected) private {
        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.RulesScheduleUpdated(_pack(_expected));
        _inbox().scheduleStop(_g, uint48(_time));
        _assertSchedule(_expected);
    }

    function _expectScheduleRulesRevert(
        uint48 _rules,
        uint256 _time,
        bytes4 _selector
    )
        private
    {
        bytes32 before = _inboxWord(RULES_SCHEDULE_SLOT);
        vm.recordLogs();
        vm.expectRevert(_selector);
        _inbox().scheduleRules(_g, _rules, uint48(_time));
        assertEq(vm.getRecordedLogs().length, 0, "no schedule update");
        assertEq(_inboxWord(RULES_SCHEDULE_SLOT), before, "slot 293 unchanged");
    }

    function _expectScheduleStopRevert(uint256 _time, bytes4 _selector) private {
        bytes32 before = _inboxWord(RULES_SCHEDULE_SLOT);
        vm.recordLogs();
        vm.expectRevert(_selector);
        _inbox().scheduleStop(_g, uint48(_time));
        assertEq(vm.getRecordedLogs().length, 0, "no schedule update");
        assertEq(_inboxWord(RULES_SCHEDULE_SLOT), before, "slot 293 unchanged");
    }

    function _recover(uint48 _rules, uint256[4] memory _expected) private {
        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.RulesScheduleUpdated(_pack(_expected));
        _inbox().recover(0, 0, 0, _NOW, _rules);
        assertEq(_inbox().recoveryGeneration(), 1, "recovered");
        _assertSchedule(_expected);
    }

    function _expectRecoverRevert(uint48 _rules) private {
        bytes32 before = _inboxWord(RULES_SCHEDULE_SLOT);
        vm.expectRevert(IEtnaInbox.InvalidRules.selector);
        _inbox().recover(0, 0, 0, _NOW, _rules);
        assertEq(_inboxWord(RULES_SCHEDULE_SLOT), before, "slot 293 unchanged");
        assertEq(_inbox().recoveryGeneration(), 0, "no recovery");
    }
}
