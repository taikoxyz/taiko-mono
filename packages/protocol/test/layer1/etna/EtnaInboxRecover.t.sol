// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MockLandProofVerifier } from "./EtnaInboxTestBase.sol";
import { EtnaLandTestBase } from "./EtnaLandTestBase.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";

/// @title EtnaInboxRecoverTest
/// @notice Governance recovery and landing across generations.
contract EtnaInboxRecoverTest is EtnaLandTestBase {
    /// @dev R2 is for a second recovery at the same c.
    uint256 private constant _LEAN_R = 11;
    uint256 private constant _LEAN_R_TIMESTAMP = 61;
    uint256 private constant _LEAN_R2 = 12;
    uint256 private constant _LEAN_R2_TIMESTAMP = 62;

    uint256 private constant _RECOVERY_C = 12;

    uint256 private constant _TWO_POW_48 = 2 ** 48;

    function setUp() public override {
        super.setUp();
        assertEq(block.number, _LEAN_R, "setUp ends at R");
        vm.warp(_LEAN_R_TIMESTAMP);
    }

    /// @dev Above the generation start, generation 1 rebuilds a different chain (1100 + x,
    /// 1200 + x).
    function _cut(uint256 _x) internal pure override returns (bytes32 el_, bytes32 comet_) {
        if (_x <= _RECOVERY_C) return super._cut(_x);
        return (bytes32(1100 + _x), bytes32(1200 + _x));
    }

    // ---------------------------------------------------------------
    // The transition
    // ---------------------------------------------------------------

    function test_recover_IncrementsGenerationAndWritesItsRecord() external {
        _land(0, 6);
        _land(6, 12);
        IEtnaInbox.Generation memory record0 = _inbox().generations(0);
        vm.roll(50);
        vm.warp(1000);

        _recover(0, 12);

        assertEq(_inbox().recoveryGeneration(), 1, "generation");
        assertEq(_inboxWord(RECOVERY_GENERATION_SLOT), bytes32(uint256(1)), "slot 268");
        _assertDefaultGeneration(1, 12, 50, 1000);
        assertEq(_inbox().generationStartHeight(), 12, "generationStartHeight");
        _assertGeneration(
            0,
            record0.startHeight,
            record0.l1BlockNumber,
            record0.l1Timestamp,
            record0.fallbackKeysHash,
            MAX_ANCHOR_AGE
        );
        assertEq(record0.fallbackKeysHash, DEFAULT_FALLBACK_KEYS_HASH, "generations(0) holds [K1]");
        _assertGeneration(2, 0, 0, 0, 0, 0);
    }

    function test_recover_PreservesSettledState() external {
        _land(0, 6);
        _land(6, 12);
        bytes32[] memory settled = _settledWords();

        vm.startStateDiffRecording();
        _recover(0, 12);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        bytes32[] memory settledAfter = _settledWords();
        for (uint256 i; i < settled.length; ++i) {
            assertEq(settledAfter[i], settled[i], "settled state");
        }
        _assertCheckpoint(12, bytes32(uint256(112)));

        uint256 writes;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.StorageAccess[] memory storageAccesses = accesses[i].storageAccesses;
            for (uint256 j; j < storageAccesses.length; ++j) {
                VmSafe.StorageAccess memory s = storageAccesses[j];
                if (s.account != inboxProxy || !s.isWrite || s.reverted) continue;
                uint256 slot = uint256(s.slot);
                assertTrue(
                    slot == RECOVERY_GENERATION_SLOT || slot == RECOVERY_NONCE_SLOT
                        || (slot >= _generationSlot(1) && slot <= _generationSlot(1) + 4)
                        || slot == RULES_SCHEDULE_SLOT,
                    string.concat("unexpected Inbox write to slot ", vm.toString(s.slot))
                );
                ++writes;
            }
        }
        assertEq(writes, 8, "eight Inbox writes including the nonce and the rules schedule");
    }

    // ---------------------------------------------------------------
    // Authorization and replay
    // ---------------------------------------------------------------

    /// @dev The caller is checked before the arguments.
    function test_recover_RevertWhen_NotOwner() external {
        bytes memory notOwner =
            abi.encodeWithSignature("Error(string)", "Ownable: caller is not the owner");

        _expectRecoverRevert(Bob, 0, 0, notOwner);
        _expectRecoverRevert(Alice, 0, 0, notOwner);
        _expectRecoverRevert(address(signalService), 0, 0, notOwner);
        _expectRecoverRevert(Bob, 5, 7, notOwner);

        _inbox().transferOwnership(Carol);
        _expectRecoverRevert(Carol, 0, 0, notOwner);
        vm.prank(Carol);
        _inbox().acceptOwnership();
        _expectRecoverRevert(address(this), 0, 0, notOwner);

        _recover(0, 0);
        assertEq(_inbox().recoveryGeneration(), 1, "Carol recovered");
    }

    /// @dev Generation 1 on generation 0; checked before the checkpoint.
    function test_recover_RevertWhen_ExpectedGenerationStale() external {
        bytes4 mismatch = IEtnaInbox.GenerationMismatch.selector;

        _expectRecoverRevert(1, 0, mismatch);
        _expectRecoverRevert(type(uint48).max, 0, mismatch);
        _expectRecoverRevert(1, 6, mismatch);

        _recover(0, 0);
        _expectRecoverRevert(0, 0, mismatch);
        _expectRecoverRevert(2, 0, mismatch);
    }

    function test_recover_RevertWhen_LandingMovedCheckpoint() external {
        bytes4 mismatch = IEtnaInbox.CheckpointMismatch.selector;
        _land(0, 6);

        _expectRecoverRevert(0, 0, mismatch);
        _expectRecoverRevert(0, 12, mismatch);

        _recover(0, 6);
        _assertDefaultGeneration(1, 6, _LEAN_R, _LEAN_R_TIMESTAMP);
    }

    function test_recover_acceptsAnyExpectedC() external {
        _land(0, 7);
        _recover(0, 7);
        _assertDefaultGeneration(1, 7, _LEAN_R, _LEAN_R_TIMESTAMP);
        assertEq(_inbox().generationStartHeight(), 7, "start height");

        _land(7, 8);
        _assertLanding(8, _record(7, 1, 8));
    }

    function test_recover_ReplayNeedsNewGeneration() external {
        _recover(0, 0);
        _assertDefaultGeneration(1, 0, _LEAN_R, _LEAN_R_TIMESTAMP);

        vm.roll(_LEAN_R2);
        vm.warp(_LEAN_R2_TIMESTAMP);
        _expectRecoverRevert(0, 0, IEtnaInbox.GenerationMismatch.selector);

        _recover(1, 0);
        assertEq(_inbox().recoveryGeneration(), 2, "generation 2");
        _assertDefaultGeneration(2, 0, _LEAN_R2, _LEAN_R2_TIMESTAMP);
        _assertDefaultGeneration(1, 0, _LEAN_R, _LEAN_R_TIMESTAMP);
        assertEq(_inbox().generationStartHeight(), 0, "same start height");
    }

    // ---------------------------------------------------------------
    // 48-bit limits and the written generation record
    // ---------------------------------------------------------------

    function test_recover_RevertWhen_GenerationWouldOverflow() external {
        uint48 last = type(uint48).max;
        _storeInboxWord(RECOVERY_GENERATION_SLOT, bytes32(uint256(last - 1)));

        _recover(last - 1, 0);
        assertEq(_inbox().recoveryGeneration(), last, "generation 2^48 - 1");
        _assertDefaultGeneration(last, 0, _LEAN_R, _LEAN_R_TIMESTAMP);

        bytes4 overflow = IEtnaInbox.ValueOverflow.selector;
        _expectRecoverRevert(last, 0, overflow);
        _assertGeneration(_TWO_POW_48, 0, 0, 0, 0, 0);
    }

    /// @dev Simulates an upgrade that wrote the next generation record without advancing the
    /// generation.
    function test_recover_RevertWhen_NextGenerationAlreadyWritten() external {
        uint256 slot = _generationSlot(1);
        _storeInboxWord(slot, bytes32(uint256(6)));
        _storeInboxWord(slot + 1, bytes32(uint256(7)));
        _storeInboxWord(slot + 2, bytes32(uint256(8)));
        _storeInboxWord(slot + 3, bytes32(uint256(9)));
        _storeInboxWord(slot + 4, bytes32(uint256(10)));

        _expectRecoverRevert(0, 0, IEtnaInbox.GenerationAlreadyWritten.selector);
        assertEq(_inbox().recoveryGeneration(), 0, "generation kept");
        _assertGeneration(1, 6, 7, 8, bytes32(uint256(9)), 10);
    }

    function test_recover_RevertWhen_TimestampOverflows48Bits() external {
        vm.warp(_TWO_POW_48);
        _expectRecoverRevert(0, 0, IEtnaInbox.ValueOverflow.selector);

        vm.warp(_TWO_POW_48 - 1);
        _recover(0, 0);
        _assertDefaultGeneration(1, 0, _LEAN_R, _TWO_POW_48 - 1);
    }

    function test_recover_RevertWhen_L1BlockOverflows48Bits() external {
        vm.roll(_TWO_POW_48);
        _expectRecoverRevert(0, 0, IEtnaInbox.ValueOverflow.selector);

        vm.roll(_TWO_POW_48 - 1);
        _recover(0, 0);
        _assertDefaultGeneration(1, 0, _TWO_POW_48 - 1, _LEAN_R_TIMESTAMP);
    }

    function test_recover_RevertWhen_NotInitialized() external {
        _deployFreshInbox(false);
        _inbox().upgradeTo(address(inboxImpl));
        assertFalse(_inbox().isInitialized(), "not initialized");

        vm.expectRevert(IEtnaInbox.NotInitialized.selector);
        _inbox().recover(0, 0, uint256(_inboxWord(RECOVERY_NONCE_SLOT)), type(uint256).max, 0);

        for (uint256 slot = 251; slot < 301; ++slot) {
            assertEq(_inboxWord(slot), 0, string.concat("slot ", vm.toString(slot)));
        }
        for (uint256 w; w < 5; ++w) {
            assertEq(_inboxWord(_generationSlot(1) + w), 0, "generations(1)");
        }
    }

    // ---------------------------------------------------------------
    // Calls, selector and reserved storage
    // ---------------------------------------------------------------

    function test_recover_MakesNoExternalCall() external {
        _land(0, 6);
        uint256 nonce = _inbox().recoveryNonce();
        EtnaInbox target = _inbox();

        vm.startStateDiffRecording();
        target.recover(0, 6, nonce, type(uint256).max, 0);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        uint256 calls;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory a = accesses[i];
            if (!_isCall(a.kind) || a.account == address(vm)) continue;
            assertEq(a.value, 0, "no ETH sent");
            if (a.account == inboxProxy) {
                assertEq(uint8(a.kind), uint8(VmSafe.AccountAccessKind.Call), "Inbox entry");
                assertEq(a.accessor, address(this), "called by the owner");
            } else if (a.account == address(inboxImpl)) {
                assertEq(uint8(a.kind), uint8(VmSafe.AccountAccessKind.DelegateCall), "Inbox impl");
            } else {
                revert(string.concat("unexpected call to ", vm.toString(a.account)));
            }
            ++calls;
        }
        assertEq(calls, 2, "the owner's call and its delegation");
        assertEq(_inbox().recoveryGeneration(), 1, "recovered");
    }

    // ---------------------------------------------------------------
    // Landing across generations
    // ---------------------------------------------------------------

    function test_land_AfterRecoveryStartsAtTheGenerationStart() external {
        _land(0, 6);
        _land(6, 12);
        IEtnaInbox.LandInput memory input = _input(12, 18);
        bytes32[] memory leaves = _leaves(12, 18);
        bytes32 generation0Statement =
            _statement(input, _inbox().landings(12), _cutHash(input, leaves));

        _recover(0, 12);
        assertEq(_inbox().generationStartHeight(), 12, "start height");

        bytes32 cutHash = _cutHash(input, leaves);
        assertEq(
            cutHash,
            keccak256(
                abi.encode(
                    bytes32("ETNA_LAND_CUTS_V1"),
                    uint256(1),
                    uint256(12),
                    uint256(18),
                    keccak256(abi.encodePacked(leaves))
                )
            ),
            "generation-1 cut hash"
        );
        bytes32 statement = _statement(input, _inbox().landings(12), cutHash);
        assertNotEq(statement, generation0Statement, "generation-1 statement");
        landVerifier.setExpectedStatementHash(statement);

        assertEq(_land(input, leaves), statement, "statement over landings(12)");
        _assertLanding(18, _record(12, 1, 18));
        _assertCheckpoint(18, bytes32(uint256(1118)));
        ICheckpointStore.Checkpoint memory saved = signalService.getCheckpoint(18);
        assertEq(saved.blockHash, 0, "root-only signal checkpoint");
        assertEq(saved.stateRoot, bytes32(uint256(318)), "signal state root");
    }

    /// @dev The leaf at c = 18 is checked against the generation-1 record, so the discarded
    /// generation-0 leaf is rejected.
    function test_land_AfterRecoveryOverlapsFromTheGenerationStart() external {
        _land(0, 6);
        _land(6, 12);
        _recover(0, 12);
        _land(12, 18);
        IEtnaInbox.Landing memory parent = _inbox().landings(12);
        assertEq(parent.generation, 0, "parent landing from generation 0");
        assertEq(_inbox().landings(18).generation, 1, "checkpoint record from generation 1");

        IEtnaInbox.LandInput memory input = _input(12, 24);
        bytes32[] memory leaves = _leaves(12, 24);
        assertEq(leaves.length, 11, "eleven heights inside (12, 24)");
        assertEq(
            leaves[5],
            keccak256(abi.encode(uint256(18), bytes32(uint256(1118)), bytes32(uint256(1218)))),
            "the leaf at 18 from the generation-1 record"
        );

        bytes32[] memory discarded = _leaves(12, 24);
        discarded[5] = _leafOf(18, bytes32(uint256(118)), bytes32(uint256(218)));
        _expectLandRevert(input, discarded, IEtnaInbox.FrontierLeafMismatch.selector);
        _expectLandRevert(_input(6, 24), _leaves(6, 24), IEtnaInbox.InvalidRange.selector);
        _expectLandRevert(_input(0, 24), _leaves(0, 24), IEtnaInbox.InvalidRange.selector);

        landVerifier.setExpectedStatementHash(_statement(input, parent, _cutHash(input, leaves)));
        _land(input, leaves);
        _assertLanding(24, _record(18, 1, 24));
        _assertCheckpoint(24, bytes32(uint256(1124)));
        _assertLanding(12, _record(6, 0, 12));
    }

    function test_land_AfterRecoveryOldGenerationProofFails() external {
        _land(0, 6);
        _land(6, 12);
        IEtnaInbox.LandInput memory input = _input(12, 18);
        bytes32[] memory leaves = _leaves(12, 18);
        bytes32 generation0Statement =
            _statement(input, _inbox().landings(12), _cutHash(input, leaves));

        _recover(0, 12);
        bytes32 generation1Statement =
            _statement(input, _inbox().landings(12), _cutHash(input, leaves));
        assertNotEq(generation1Statement, generation0Statement, "statements differ");

        landVerifier.setExpectedStatementHash(generation0Statement);
        _expectLandRevert(input, leaves, MockLandProofVerifier.ProofRejected.selector);

        landVerifier.setExpectedStatementHash(generation1Statement);
        assertEq(_land(input, leaves), generation1Statement, "generation-1 proof");
    }

    function test_land_RecoveryStartLandingIsUntouched() external {
        _land(0, 6);
        _land(6, 12);
        IEtnaInbox.Landing memory atStart = _record(6, 0, 12);
        assertEq(atStart.cometHash, bytes32(uint256(212)), "generation-0 Comet hash");
        _assertLanding(12, atStart);

        _recover(0, 12);
        _assertLanding(12, atStart);

        _land(12, 18);
        _assertLanding(12, atStart);
        _assertLanding(18, _record(12, 1, 18));
        _assertLanding(6, _record(0, 0, 6));
        ICheckpointStore.Checkpoint memory saved = signalService.getCheckpoint(12);
        assertEq(saved.blockHash, 0, "root-only signal checkpoint at 12");
        assertEq(saved.stateRoot, bytes32(uint256(312)), "signal state root at 12");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev The owner recovers, expecting the `Recovered` event.
    function _recover(uint48 _generation, uint256 _c) private {
        bytes32 keysHash = _inbox().fallbackKeysHash();
        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.Recovered(_generation + 1, _c, block.number, block.timestamp, keysHash);
        vm.prank(_inbox().owner());
        _inbox()
            .recover(
                _generation, _c, uint256(_inboxWord(RECOVERY_NONCE_SLOT)), type(uint256).max, 0
            );
    }

    /// @dev Expects the owner's recovery to revert with `_selector`, writing nothing.
    function _expectRecoverRevert(
        uint48 _generation,
        uint256 _c,
        bytes4 _selector
    )
        private
    {
        _expectRecoverRevert(_inbox().owner(), _generation, _c, abi.encodeWithSelector(_selector));
    }

    /// @dev Expects `_caller`'s recovery to revert with `_revertData`, writing nothing.
    function _expectRecoverRevert(
        address _caller,
        uint48 _generation,
        uint256 _c,
        bytes memory _revertData
    )
        private
    {
        bytes32[] memory before = _recoveryState();
        vm.expectRevert(_revertData);
        vm.prank(_caller);
        _inbox()
            .recover(
                _generation, _c, uint256(_inboxWord(RECOVERY_NONCE_SLOT)), type(uint256).max, 0
            );
        bytes32[] memory afterRevert = _recoveryState();
        assertEq(afterRevert.length, before.length, "state shape");
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterRevert[i], before[i], "no state change");
        }
    }

    /// @dev The words a recovery may write, and those it must not.
    function _recoveryState() private view returns (bytes32[] memory words_) {
        uint256 generation = _inbox().recoveryGeneration();
        uint256 c = _inbox().lastCheckpoint().height;
        words_ = new bytes32[](20);
        uint256 n;
        words_[n++] = _inboxWord(RECOVERY_GENERATION_SLOT);
        words_[n++] = _inboxWord(RECOVERY_NONCE_SLOT);
        words_[n++] = _inboxWord(RULES_SCHEDULE_SLOT);
        words_[n++] = _inboxWord(LAST_CHECKPOINT_HEIGHT_SLOT);
        words_[n++] = _inboxWord(LAST_CHECKPOINT_HASH_SLOT);
        for (uint256 w; w < 5; ++w) {
            words_[n++] = _inboxWord(_generationSlot(generation) + w);
            words_[n++] = _inboxWord(_generationSlot(generation + 1) + w);
            words_[n++] = _inboxWord(_landingSlot(c) + w);
        }
    }

    /// @dev Slots 258-284 except the generation, landings and checkpoints at 0, 6, 12,
    /// generations(0).
    function _settledWords() private view returns (bytes32[] memory words_) {
        words_ = new bytes32[](26 + 9 + 9 + 5);
        uint256 n;
        for (uint256 slot = INITIALIZATION_STATUS_SLOT; slot <= RESERVED_SLOT_284; ++slot) {
            if (slot != RECOVERY_GENERATION_SLOT) {
                words_[n++] = _inboxWord(slot);
            }
        }
        for (uint256 h; h <= 12; h += 6) {
            for (uint256 w; w < 3; ++w) {
                words_[n++] = _inboxWord(_landingSlot(h) + w);
            }
            ICheckpointStore.Checkpoint memory saved = signalService.getCheckpoint(uint48(h));
            words_[n++] = bytes32(uint256(saved.blockNumber));
            words_[n++] = saved.blockHash;
            words_[n++] = saved.stateRoot;
        }
        for (uint256 w; w < 5; ++w) {
            words_[n++] = _inboxWord(_generationSlot(0) + w);
        }
        assertEq(n, words_.length, "settled words");
    }

    /// @dev `_assertGeneration` of a record written while slots 278 and 282 held the base's values.
    function _assertDefaultGeneration(
        uint256 _generation,
        uint256 _startHeight,
        uint256 _l1BlockNumber,
        uint256 _l1Timestamp
    )
        private
        view
    {
        _assertGeneration(
            _generation,
            _startHeight,
            _l1BlockNumber,
            _l1Timestamp,
            DEFAULT_FALLBACK_KEYS_HASH,
            MAX_ANCHOR_AGE
        );
    }

    /// @dev Checks the getter and all five words of the slot 290 record.
    function _assertGeneration(
        uint256 _generation,
        uint256 _startHeight,
        uint256 _l1BlockNumber,
        uint256 _l1Timestamp,
        bytes32 _fallbackKeysHash,
        uint256 _maxAnchorAge
    )
        private
        view
    {
        IEtnaInbox.Generation memory record = _inbox().generations(_generation);
        assertEq(record.startHeight, _startHeight, "generation startHeight");
        assertEq(record.l1BlockNumber, _l1BlockNumber, "generation l1BlockNumber");
        assertEq(record.l1Timestamp, _l1Timestamp, "generation l1Timestamp");
        assertEq(record.fallbackKeysHash, _fallbackKeysHash, "generation fallbackKeysHash");
        assertEq(record.maxAnchorAge, _maxAnchorAge, "generation maxAnchorAge");
        uint256 slot = _generationSlot(_generation);
        assertEq(uint256(_inboxWord(slot)), _startHeight, "slot 290 word 1");
        assertEq(uint256(_inboxWord(slot + 1)), _l1BlockNumber, "slot 290 word 2");
        assertEq(uint256(_inboxWord(slot + 2)), _l1Timestamp, "slot 290 word 3");
        assertEq(_inboxWord(slot + 3), _fallbackKeysHash, "slot 290 word 4");
        assertEq(uint256(_inboxWord(slot + 4)), _maxAnchorAge, "slot 290 word 5");
    }
}
