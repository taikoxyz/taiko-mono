// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxSwitchTestBase } from "./EtnaInboxSwitchTestBase.sol";
import { MockUnzenInbox } from "./MockUnzenInbox.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { IUnzenProposeCutoff } from "src/layer1/etna/iface/IUnzenProposeCutoff.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @title EtnaInboxSwitchTest
/// @notice The Etna start on a network that switches from Unzen.
contract EtnaInboxSwitchTest is EtnaInboxSwitchTestBase {
    uint256 private constant _TWO_POW_48 = 2 ** 48;

    // ---------------------------------------------------------------
    // init
    // ---------------------------------------------------------------

    function test_init_SwitchingNetworkWritesNoStart() external {
        assertTrue(_inbox().isInitialized(), "initialized");
        assertEq(_inboxWord(GENESIS_PACKED_SLOT), 0, "272");
        assertEq(_inboxWord(GENESIS_BLOCK_HASH_SLOT), 0, "273");
        assertEq(_inboxWord(GENESIS_STATE_ROOT_SLOT), 0, "274");
        _assertCheckpoint(0, 0);
        for (uint256 w; w < 4; ++w) {
            assertEq(_inboxWord(_landingSlot(0) + w), 0, "landings(0)");
        }
        for (uint256 w; w < 5; ++w) {
            assertEq(_inboxWord(_generationSlot(0) + w), 0, "generations(0)");
        }
        _assertStart(0, 0);
        vm.expectRevert(SignalService.SS_CHECKPOINT_NOT_FOUND.selector);
        signalService.getCheckpoint(0);
        vm.expectRevert(IEtnaInbox.StartNotWritten.selector);
        _inbox().generationStartHeight();

        _expectLandRevert(_input(0, 6), _leaves(0, 6), IEtnaInbox.MissingParentLanding.selector);
        vm.expectRevert(IEtnaInbox.StartNotWritten.selector);
        _inbox().recover(0, 0, 0, type(uint256).max, 0);

        _inbox().invalidateRecoveryNonce(0);
        _inbox().scheduleStop(0, uint48(block.timestamp + MAX_ANCHOR_AGE));
        assertEq(_inbox().recoveryNonce(), 1, "nonce invalidated");
    }

    function test_init_RevertWhen_GenesisDoesNotMatchTheNetwork() external {
        _deployFreshInbox(_switchConfig(), _switchInitParams(), false);
        IEtnaInbox.InitParams memory params = _switchInitParams();
        params.genesisBlockHash = _startHash();
        vm.expectRevert(IEtnaInbox.InvalidGenesis.selector);
        _upgradeAndInit(inboxImpl, params);
        params = _switchInitParams();
        params.genesisStateRoot = _startStateRoot();
        vm.expectRevert(IEtnaInbox.InvalidGenesis.selector);
        _upgradeAndInit(inboxImpl, params);

        _deployFreshInbox(_defaultConfig(), _switchInitParams(), false);
        vm.expectRevert(IEtnaInbox.InvalidGenesis.selector);
        _upgradeAndInit(inboxImpl, _switchInitParams());
    }

    function test_constructor_RevertWhen_SwitchConfigIsMixed() external {
        IEtnaInbox.Config memory config = _switchConfig();
        config.etnaForkTime = 0;
        vm.expectRevert(IEtnaInbox.InvalidSwitchConfig.selector);
        new EtnaInbox(config);

        config = _switchConfig();
        config.unzenInbox = address(0);
        vm.expectRevert(IEtnaInbox.InvalidSwitchConfig.selector);
        new EtnaInbox(config);

        config = _switchConfig();
        config.genesisSetter = address(0);
        vm.expectRevert(IEtnaInbox.InvalidSwitchConfig.selector);
        new EtnaInbox(config);

        config = _defaultConfig();
        config.genesisSetter = GENESIS_SETTER;
        vm.expectRevert(IEtnaInbox.InvalidSwitchConfig.selector);
        new EtnaInbox(config);

        assertEq(new EtnaInbox(_switchConfig()).genesisSetter(), GENESIS_SETTER, "switching");
        assertEq(new EtnaInbox(_defaultConfig()).genesisSetter(), address(0), "new network");

        config = _switchConfig();
        config.unzenInbox = address(0xC0DE);
        vm.expectRevert(IEtnaInbox.InvalidSwitchConfig.selector);
        new EtnaInbox(config);
    }

    // ---------------------------------------------------------------
    // setEtnaGenesis
    // ---------------------------------------------------------------

    function test_setEtnaGenesis_LatchesTheFinalizedUnzenTip() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);
        _assertSignalCheckpoint(S, _startStateRoot());
        uint256 b = block.number;
        vm.expectCall(
            address(signalService),
            abi.encodeWithSelector(ICheckpointStore.saveCheckpoint.selector),
            0
        );
        vm.expectCall(address(unzen), abi.encodeCall(IUnzenProposeCutoff.proposeCutoff, ()));
        vm.expectCall(address(unzen), abi.encodeCall(MockUnzenInbox.getCoreState, ()));
        vm.expectCall(
            address(signalService), abi.encodeCall(ICheckpointStore.getCheckpoint, (uint48(S)))
        );
        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.StartWritten(S, _startHash(), _startStateRoot());
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S));

        assertEq(uint256(_inboxWord(GENESIS_PACKED_SLOT)), S | b << 48, "272");
        assertEq(_inboxWord(GENESIS_BLOCK_HASH_SLOT), _startHash(), "273");
        assertEq(_inboxWord(GENESIS_STATE_ROOT_SLOT), _startStateRoot(), "274");
        IEtnaInbox.Generation memory record = _inbox().generations(0);
        assertEq(record.startHeight, S, "generation startHeight");
        assertEq(record.l1BlockNumber, b, "L1_0");
        assertEq(record.l1Timestamp, FORK_TIME, "generation l1Timestamp");
        assertEq(record.fallbackKeysHash, _inboxWord(FALLBACK_KEYS_HASH_SLOT), "generation word 4");
        assertEq(_inboxWord(_generationSlot(0) + 3), DEFAULT_FALLBACK_KEYS_HASH, "slot 278 at S");
        assertEq(_inbox().generationStartHeight(), S, "generationStartHeight");
        _assertCheckpoint(S, _startHash());
        _assertLanding(S, _record(S, 0, S));
        _assertStart(S, _startHash());
        _assertSignalCheckpoint(S, _startStateRoot());
    }

    /// @dev The caller is checked first, before the fork time and initialization.
    function test_setEtnaGenesis_RevertWhen_CallerIsNotTheGenesisSetter() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);
        _expectSetEtnaGenesisRevertFrom(Carol, S, IEtnaInbox.NotGenesisSetter.selector);
        _expectSetEtnaGenesisRevertFrom(address(this), S, IEtnaInbox.NotGenesisSetter.selector);
        _expectSetEtnaGenesisRevertFrom(address(unzen), S, IEtnaInbox.NotGenesisSetter.selector);
        vm.warp(FORK_TIME - 1);
        _expectSetEtnaGenesisRevertFrom(Carol, S, IEtnaInbox.NotGenesisSetter.selector);

        vm.warp(FORK_TIME);
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S));
        _assertStart(S, _startHash());

        _deployFreshInbox(_switchConfig(), _switchInitParams(), false);
        _inbox().upgradeTo(address(inboxImpl));
        _expectSetEtnaGenesisRevertFrom(Carol, S, IEtnaInbox.NotGenesisSetter.selector);
    }

    /// @dev Slot 278 is read at the start write, not at `init`.
    function test_setEtnaGenesis_RecordsTheFallbackKeysHashAtTheStartWrite() external {
        IEtnaInbox.FallbackKey[] memory keys = _sortedKeys(3);
        _inbox().setFallbackKeys(keys);
        bytes32 keysHash = _fallbackKeysHash(keys);
        assertTrue(keysHash != DEFAULT_FALLBACK_KEYS_HASH, "a new list");

        _writeStart();

        assertEq(
            _inbox().generations(0).fallbackKeysHash, keysHash, "generations(0).fallbackKeysHash"
        );
        assertEq(_inboxWord(_generationSlot(0) + 3), keysHash, "generation word 4");
    }

    /// @dev Slot 282 is copied at the start write, not at `init`.
    function test_setEtnaGenesis_RecordsTheSlot282WordAtTheStartWrite() external {
        _rewriteSlot282(3 * MAX_ANCHOR_AGE);
        bytes32 word = _inboxWord(MAX_ANCHOR_AGE_SLOT);
        assertTrue(uint256(word) != MAX_ANCHOR_AGE, "a rewritten word");

        _writeStart();

        assertEq(
            _inbox().generations(0).maxAnchorAge, 3 * MAX_ANCHOR_AGE, "generations(0) maxAnchorAge"
        );
        assertEq(_inboxWord(_generationSlot(0) + 4), word, "generation word 5");
    }

    /// @dev Before the start write no generation record exists to read.
    function test_schedule_ReadsSlot282OnlyWhileTheStartIsUnwritten() external {
        uint256 m = MAX_ANCHOR_AGE;
        _assertStopLead(block.timestamp + m);
        _assertRulesLead(block.timestamp + m);
        _rewriteSlot282(3 * m);
        _assertStopLead(block.timestamp + 3 * m);
        _assertRulesLead(block.timestamp + 3 * m);

        _writeStart();
        assertEq(_inbox().generations(0).maxAnchorAge, 3 * m, "copied");
        _rewriteSlot282(m);
        _assertStopLead(FORK_TIME + 3 * m);
        _assertRulesLead(FORK_TIME + 3 * m);
    }

    function test_setEtnaGenesis_RevertWhen_BeforeTheForkTime() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME - 1);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.BeforeEtnaForkTime.selector);
    }

    function test_setEtnaGenesis_RevertWhen_ProposalsAreNotClosed() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);

        unzen.setProposeCutoffReverts(true);
        _expectSetEtnaGenesisRevert(S, MockUnzenInbox.ProposeCutoffUnavailable.selector);
        unzen.setProposeCutoffReverts(false);

        unzen.setProposeCutoff(0);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.ProposalsNotClosed.selector);

        unzen.setProposeCutoff(FORK_TIME + 1);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.ProposalsNotClosed.selector);
    }

    function test_setEtnaGenesis_CutoffReachedExactly() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME + 100);
        unzen.setProposeCutoff(FORK_TIME + 100);
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S));
        _assertStart(S, _startHash());
    }

    function test_setEtnaGenesis_RevertWhen_RepeatedUninitializedOrNotSwitching() external {
        _writeStart();
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.StartAlreadyWritten.selector);

        _deployFreshInbox(_switchConfig(), _switchInitParams(), false);
        _inbox().upgradeTo(address(inboxImpl));
        vm.warp(FORK_TIME);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.NotInitialized.selector);

        // A new network has no genesis setter; even the zero address finds the latch closed.
        _deployFreshInbox(true);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.NotGenesisSetter.selector);
        _expectSetEtnaGenesisRevertFrom(address(0), S, IEtnaInbox.StartAlreadyWritten.selector);
        _storeInboxWord(GENESIS_BLOCK_HASH_SLOT, 0);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.NotGenesisSetter.selector);
        _expectSetEtnaGenesisRevertFrom(address(0), S, IEtnaInbox.NotSwitching.selector);
    }

    function test_setEtnaGenesis_HeightBoundaries() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);
        _expectSetEtnaGenesisRevert(0, IEtnaInbox.InvalidStart.selector);

        (bool ok,) = inboxProxy.call(abi.encodeWithSignature("setEtnaGenesis(uint48)", _TWO_POW_48));
        assertFalse(ok, "2^48 does not decode");
        _assertStart(0, 0);

        bytes32 tip = bytes32(uint256(0x7e));
        unzen.setCoreState(8, 7, tip);
        _forwardUnzenCheckpoint(_TWO_POW_48 - 1, tip, bytes32(uint256(0x7f)));
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(type(uint48).max);
        _assertStart(_TWO_POW_48 - 1, tip);
    }

    function test_setEtnaGenesis_RevertWhen_UnzenIsNotFinalized() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);
        unzen.setCoreState(9, 7, _startHash());
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.UnzenNotFinalized.selector);

        bytes32 tip = bytes32(uint256(0x7e));
        unzen.setCoreState(9, 8, tip);
        _forwardUnzenCheckpoint(S + 3, tip, bytes32(uint256(0x7f)));
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S + 3));
        _assertStart(S + 3, tip);
    }

    /// @dev L1 does not tie the finalized hash to a height, so a wrong S latches; nodes and
    /// guests reject the mismatch later.
    function test_setEtnaGenesis_LatchesAnEarlierCheckpointedHeightOnce() external {
        _finalizeUnzen();
        bytes32 earlierRoot = _stateRoot(S - 1);
        _forwardUnzenCheckpoint(S - 1, bytes32(100 + S - 1), earlierRoot);
        vm.warp(FORK_TIME);

        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.StartWritten(S - 1, _startHash(), earlierRoot);
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S - 1));
        _assertStart(S - 1, _startHash());
        assertEq(_inboxWord(GENESIS_STATE_ROOT_SLOT), earlierRoot, "274");
        assertEq(_inbox().generationStartHeight(), S - 1, "generationStartHeight");

        _expectSetEtnaGenesisRevert(S, IEtnaInbox.StartAlreadyWritten.selector);
        _expectSetEtnaGenesisRevert(S - 1, IEtnaInbox.StartAlreadyWritten.selector);
    }

    function test_setEtnaGenesis_RevertWhen_TheCheckpointOrTheFinalizedHashIsMissing() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);

        _expectSetEtnaGenesisRevert(S + 1, SignalService.SS_CHECKPOINT_NOT_FOUND.selector);
        unzen.setCoreState(8, 7, 0);
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.UnzenTipHashZero.selector);

        // The SignalService rejects saving a zero state root, so it is mocked.
        unzen.setCoreState(8, 7, _startHash());
        vm.mockCall(
            address(signalService),
            abi.encodeCall(ICheckpointStore.getCheckpoint, (uint48(S))),
            abi.encode(
                ICheckpointStore.Checkpoint({ blockNumber: uint48(S), blockHash: 0, stateRoot: 0 })
            )
        );
        _expectSetEtnaGenesisRevert(S, IEtnaInbox.InvalidStart.selector);
        vm.clearMockedCalls();
    }

    // ---------------------------------------------------------------
    // The Unzen checkpoint forwarder
    // ---------------------------------------------------------------

    function test_saveCheckpoint_ForwardsAnyHeightBeforeTheStart() external {
        _forwardUnzenCheckpoint(S + 600, bytes32(uint256(1)), bytes32(uint256(2)));
        _forwardUnzenCheckpoint(1, bytes32(uint256(3)), bytes32(uint256(4)));

        _assertSignalCheckpoint(S + 600, bytes32(uint256(2)));
        _assertSignalCheckpoint(1, bytes32(uint256(4)));
    }

    function test_saveCheckpoint_ClosedAtEveryHeightOnceTheStartIsWritten() external {
        _writeStart();
        uint256[3] memory heights = [S - 1, S, S + 1];
        for (uint256 i; i < heights.length; ++i) {
            vm.expectRevert(IEtnaInbox.ForwardingClosed.selector);
            _forwardUnzenCheckpoint(heights[i], bytes32(uint256(1)), bytes32(uint256(2)));
        }
        _assertSignalCheckpoint(S, _startStateRoot());
        vm.expectRevert(SignalService.SS_CHECKPOINT_NOT_FOUND.selector);
        signalService.getCheckpoint(uint48(S - 1));
        vm.expectRevert(SignalService.SS_CHECKPOINT_NOT_FOUND.selector);
        signalService.getCheckpoint(uint48(S + 1));
    }

    function test_saveCheckpoint_RevertWhen_CallerIsNotTheUnzenInbox() external {
        ICheckpointStore.Checkpoint memory checkpoint = ICheckpointStore.Checkpoint({
            blockNumber: uint48(S), blockHash: bytes32(uint256(1)), stateRoot: bytes32(uint256(2))
        });
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        EtnaInbox(inboxProxy).saveCheckpoint(checkpoint);
        vm.prank(Carol);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        EtnaInbox(inboxProxy).saveCheckpoint(checkpoint);

        _deployFreshInbox(true);
        vm.prank(address(unzen));
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        EtnaInbox(inboxProxy).saveCheckpoint(checkpoint);
    }

    function test_saveCheckpoint_IgnoresPauseAndInitialization() external {
        EssentialContract(inboxProxy).pause();
        _forwardUnzenCheckpoint(S, _startHash(), _startStateRoot());
        _assertSignalCheckpoint(S, _startStateRoot());

        _deployFreshInbox(_switchConfig(), _switchInitParams(), false);
        EssentialContract(inboxProxy).upgradeTo(address(inboxImpl));
        assertFalse(_inbox().isInitialized(), "uninitialized");
        _forwardUnzenCheckpoint(S, _startHash(), _startStateRoot());
        _assertSignalCheckpoint(S, _startStateRoot());

        vm.expectRevert(SignalService.SS_INVALID_CHECKPOINT.selector);
        _forwardUnzenCheckpoint(S, _startHash(), 0);
    }

    // ---------------------------------------------------------------
    // Landing from S
    // ---------------------------------------------------------------

    function test_land_AnyHeightFromTheStart() external {
        _writeStart();
        _land(S, S + 2);
        _land(S + 2, S + 8);
        _land(S + 8, S + 18);
        _assertLanding(S + 18, _record(S + 8, 0, S + 18));
    }

    function test_land_FirstLandingReadsNoUnzenState() external {
        _writeStart();
        unzen.setCoreState(9, 7, bytes32(uint256(1)));
        unzen.setProposeCutoffReverts(true);
        vm.expectCall(address(unzen), "", 0);
        _land(S, S + 6);
        _assertCheckpoint(S + 6, bytes32(100 + S + 6));
    }

    function test_start_SurvivesRecoveryAtTheStart() external {
        _writeStart();
        bytes32[3] memory start = [
            _inboxWord(GENESIS_PACKED_SLOT),
            _inboxWord(GENESIS_BLOCK_HASH_SLOT),
            _inboxWord(GENESIS_STATE_ROOT_SLOT)
        ];
        _inbox().recover(0, S, 0, type(uint256).max, 0);
        assertEq(_inbox().generationStartHeight(), S, "generation 1 starts at S");
        unzen.setCoreState(9, 7, bytes32(uint256(1)));
        vm.expectCall(address(unzen), "", 0);
        _land(S, S + 6);
        assertEq(_inbox().landings(S + 6).generation, 1, "generation 1 landing");

        assertEq(_inboxWord(GENESIS_PACKED_SLOT), start[0], "272 unchanged");
        assertEq(_inboxWord(GENESIS_BLOCK_HASH_SLOT), start[1], "273 unchanged");
        assertEq(_inboxWord(GENESIS_STATE_ROOT_SLOT), start[2], "274 unchanged");
        _assertSignalCheckpoint(S, _startStateRoot());
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _expectSetEtnaGenesisRevert(uint256 _s, bytes4 _selector) private {
        _expectSetEtnaGenesisRevertFrom(GENESIS_SETTER, _s, _selector);
    }

    /// @dev Expects `_caller`'s `setEtnaGenesis(_s)` to revert with `_selector`, writing no start.
    function _expectSetEtnaGenesisRevertFrom(
        address _caller,
        uint256 _s,
        bytes4 _selector
    )
        private
    {
        bytes32[4] memory before = [
            _inboxWord(GENESIS_PACKED_SLOT),
            _inboxWord(GENESIS_BLOCK_HASH_SLOT),
            _inboxWord(LAST_CHECKPOINT_HEIGHT_SLOT),
            _inboxWord(_generationSlot(0) + 1)
        ];
        vm.expectRevert(_selector);
        vm.prank(_caller);
        _inbox().setEtnaGenesis(uint48(_s));
        assertEq(_inboxWord(GENESIS_PACKED_SLOT), before[0], "272 unchanged");
        assertEq(_inboxWord(GENESIS_BLOCK_HASH_SLOT), before[1], "273 unchanged");
        assertEq(_inboxWord(LAST_CHECKPOINT_HEIGHT_SLOT), before[2], "270 unchanged");
        assertEq(_inboxWord(_generationSlot(0) + 1), before[3], "generations(0) unchanged");
    }

    /// @dev Checks a root-only SignalService checkpoint.
    function _assertSignalCheckpoint(uint256 _height, bytes32 _stateRoot) private view {
        ICheckpointStore.Checkpoint memory checkpoint = signalService.getCheckpoint(uint48(_height));
        assertEq(checkpoint.blockHash, 0, "checkpoint hash");
        assertEq(checkpoint.stateRoot, _stateRoot, "checkpoint state root");
        assertEq(signalService.getStateRoot(uint64(_height)), _stateRoot, "getStateRoot");
    }

    function _assertStart(uint256 _height, bytes32 _blockHash) private view {
        (uint48 height, bytes32 blockHash) = _inbox().etnaStart();
        assertEq(height, _height, "etnaStart height");
        assertEq(blockHash, _blockHash, "etnaStart hash");
        assertEq(_inboxWord(GENESIS_BLOCK_HASH_SLOT), _blockHash, "273");
    }

    /// @dev Checks the earliest rules time, then reverts the schedule, which could not be changed.
    function _assertRulesLead(uint256 _earliest) private {
        vm.expectRevert(IEtnaInbox.InvalidScheduleTime.selector);
        _inbox().scheduleRules(0, 1, uint48(_earliest - 1));
        uint256 snapshot = vm.snapshotState();
        _inbox().scheduleRules(0, 1, uint48(_earliest));
        IEtnaInbox.RulesSchedule memory schedule = _inbox().rulesSchedule();
        assertEq(schedule.nextRules, 1, "ruleset 1 scheduled");
        assertEq(schedule.rulesTime, _earliest, "at the earliest time");
        assertTrue(vm.revertToState(snapshot), "schedule undone");
    }

    /// @dev Checks the earliest stop time, then reverts the stop, which could not be cancelled.
    function _assertStopLead(uint256 _earliest) private {
        vm.expectRevert(IEtnaInbox.InvalidStop.selector);
        _inbox().scheduleStop(0, uint48(_earliest - 1));
        uint256 snapshot = vm.snapshotState();
        _inbox().scheduleStop(0, uint48(_earliest));
        assertEq(_inbox().rulesSchedule().stopTime, _earliest, "stop at the earliest time");
        assertTrue(vm.revertToState(snapshot), "stop undone");
    }
}
