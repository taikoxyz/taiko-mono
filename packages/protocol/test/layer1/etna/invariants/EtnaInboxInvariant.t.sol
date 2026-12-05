// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "../EtnaInboxTestBase.sol";
import { EtnaInboxHandler } from "./EtnaInboxHandler.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";

/// @title EtnaInboxInvariantTest
/// @notice Etna Inbox invariants under random sequences of `EtnaInboxHandler` actions.
/// @dev Foundry asserts only one invariant per campaign, so every invariant also asserts that the
/// handler saw no violation of any kind.
/// forge-config: default.invariant.depth = 50
/// forge-config: default.invariant.fail_on_revert = true
contract EtnaInboxInvariantTest is EtnaInboxTestBase {
    /// @dev Height step; 1 since a landing may end at any height above the checkpoint.
    uint256 internal constant K = 1;

    /// @dev High enough that EIP-2935 references of up to 8191 blocks exist.
    uint256 internal constant L1_HEAD = 20_000;

    /// @dev Small, so landings reach back over several checkpoints.
    uint64 internal constant BATCH_LIMIT = 64;

    bytes32 internal constant BLANK_TX_HASH = keccak256("");

    EtnaInbox internal inbox;
    EtnaInboxHandler internal handler;

    function setUp() public override {
        super.setUp();
        vm.warp(block.timestamp + 12 * (L1_HEAD - block.number));
        vm.roll(L1_HEAD);

        IEtnaInbox.Config memory config = _defaultConfig();
        config.maxBatchBlocks = BATCH_LIMIT;
        _upgradeAndInit(_newInboxImpl(config), _defaultInitParams());
        inbox = EtnaInbox(inboxProxy);

        // Rebuilt, not read back.
        bytes32 configHash = keccak256(
            abi.encode(
                bytes32("ETNA_CONFIG_V1"),
                uint256(L2_CHAIN_ID),
                ETNA_STAKING,
                uint256(UNSETTLED_LIMIT)
            )
        );
        handler = new EtnaInboxHandler(
            EtnaInboxHandler.Deployment({
                inbox: inbox,
                signalService: signalService,
                verifier: landVerifier,
                owner: address(this),
                l2ChainId: L2_CHAIN_ID,
                maxBatchBlocks: BATCH_LIMIT,
                forcedInclusionFeeInGwei: FORCED_INCLUSION_FEE_GWEI,
                forcedInclusionFeeDoubleThreshold: FORCED_INCLUSION_FEE_DOUBLE_THRESHOLD,
                configHash: configHash,
                genesisBlockHash: GENESIS_BLOCK_HASH,
                genesisStateRoot: GENESIS_STATE_ROOT,
                fallbackKeys: _defaultFallbackKeys(),
                minTotalStake: MIN_TOTAL_STAKE,
                forcedInclusionConfig: IEtnaInbox.ForcedInclusionConfig({
                    forcedInclusionDelay: uint48(FORCED_INCLUSION_DELAY),
                    maxAnchorAge: uint48(MAX_ANCHOR_AGE)
                }),
                keyPool: _sortedKeys(8)
            })
        );

        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = EtnaInboxHandler.saveForcedInclusion.selector;
        selectors[1] = EtnaInboxHandler.land.selector;
        selectors[2] = EtnaInboxHandler.recover.selector;
        selectors[3] = EtnaInboxHandler.sweep.selector;
        selectors[4] = EtnaInboxHandler.forceEther.selector;
        selectors[5] = EtnaInboxHandler.advanceBlocks.selector;
        selectors[6] = EtnaInboxHandler.invalidateRecoveryNonce.selector;
        selectors[7] = EtnaInboxHandler.setFallbackKeys.selector;
        selectors[8] = EtnaInboxHandler.setMinTotalStake.selector;
        selectors[9] = EtnaInboxHandler.rewriteForcedInclusionConfig.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        // Foundry refunds unused gas to the sender; a fuzzed sender could be a tracked account.
        targetSender(makeAddr("invariant sender"));
    }

    function _initializeOnSetUp() internal pure override returns (bool) {
        return false;
    }

    /// @notice 1. c is the last landed height; the SignalService holds every landed state root.
    function invariant_checkpointOnlyForward() external view {
        _assertModelHeld();
        uint256 count = handler.checkpointCount();
        assertEq(count, handler.landings() + 1, "one landed height per successful landing");
        uint256 c = handler.checkpointAt(count - 1);
        IEtnaInbox.LandedCheckpoint memory checkpoint = inbox.lastCheckpoint();
        assertEq(checkpoint.height, c, "c is the last landed height");
        assertEq(checkpoint.blockHash, handler.cutAt(c).elHash, "c's block hash");
        assertEq(uint256(_word(LAST_CHECKPOINT_HEIGHT_SLOT)), c, "slot 270");
        assertEq(_word(LAST_CHECKPOINT_HASH_SLOT), checkpoint.blockHash, "slot 271");

        for (uint256 i; i < count; ++i) {
            uint256 height = handler.checkpointAt(i);
            if (i != 0) assertGt(height, handler.checkpointAt(i - 1), "strictly increasing");
            EtnaInboxHandler.Cut memory cut = handler.cutAt(height);
            ICheckpointStore.Checkpoint memory saved = signalService.getCheckpoint(uint48(height));
            assertEq(saved.blockHash, 0, "SignalService block hash");
            assertEq(saved.stateRoot, cut.stateRoot, "SignalService state root");
        }
    }

    /// @notice 2. Following `parentHeight` from c visits every landed height down to 0; no other
    /// height up to c + 64 has a record.
    function invariant_landingRecordsFormTheActualChain() external view {
        _assertModelHeld();
        uint256 remaining = handler.checkpointCount();
        uint256 c = inbox.lastCheckpoint().height;
        uint256 x = c;
        while (true) {
            assertGt(remaining, 0, "more records than landings");
            --remaining;
            assertEq(x, handler.checkpointAt(remaining), "the chain visits every landed height");
            IEtnaInbox.Landing memory record = inbox.landings(x);
            _assertRecord(x, record, handler.recordAt(x));
            if (x == 0) break;
            assertLt(record.parentHeight, x, "parent below the record");
            for (uint256 y = record.parentHeight + K; y < x; y += K) {
                assertEq(inbox.landings(y).elHash, 0, "no record between landed heights");
            }
            x = record.parentHeight;
        }
        assertEq(remaining, 0, "the chain reaches block 0 through every landing");
        for (uint256 y = c + K; y <= c + BATCH_LIMIT; y += K) {
            assertEq(inbox.landings(y).elHash, 0, "no record above c");
        }
    }

    /// @notice 3. One generation per recovery; origins are written once and start at most at c.
    function invariant_generationsAndOriginsAreWriteOnce() external view {
        _assertModelHeld();
        uint48 generation = inbox.recoveryGeneration();
        assertEq(generation, handler.recoveries(), "one generation per recovery");
        assertEq(generation, handler.ghostGeneration(), "the model's generation");
        assertEq(uint256(_word(RECOVERY_GENERATION_SLOT)), generation, "slot 268");
        for (uint256 g; g <= generation; ++g) {
            _assertOrigin(g, handler.originAt(g));
        }
        IEtnaInbox.Origin memory unwritten;
        _assertOrigin(uint256(generation) + 1, unwritten);

        IEtnaInbox.Origin memory current = handler.originAt(generation);
        assertEq(inbox.generationStartHeight(), current.startHeight, "generationStartHeight");
        assertLe(inbox.generationStartHeight(), inbox.lastCheckpoint().height, "start <= c");
    }

    /// @notice 4. Balance = fees + forced ETH - swept; the treasury holds exactly what was swept.
    function invariant_balanceIsFeesPlusForcedMinusSwept() external view {
        _assertModelHeld();
        assertEq(
            address(inbox).balance,
            handler.feesCharged() + handler.forcedEther() - handler.swept(),
            "balance = fees + forced - swept"
        );
        assertEq(PROTOCOL_FEE_RECIPIENT.balance, handler.swept(), "the treasury got every sweep");
    }

    /// @notice 5. The queue pointers and every entry match the model; blanked entries hold
    /// keccak256(""); nothing is stored at the tail.
    function invariant_forcedInclusionQueueFollowsSavesLandingsAndBlanking() external view {
        _assertModelHeld();
        (uint48 head, uint48 tail) = inbox.getForcedInclusionState();
        assertLe(head, tail, "head <= tail");
        assertEq(head, handler.ghostHead(), "the head moves only with landings");
        assertEq(tail, handler.ghostTail(), "the tail counts the saves");
        assertEq(
            head, inbox.landings(inbox.lastCheckpoint().height).head, "c's record holds the head"
        );
        assertEq(
            uint256(_word(FORCED_INCLUSION_HEAD_TAIL_SLOT)),
            uint256(head) | (uint256(tail) << 48),
            "slot 281"
        );

        for (uint256 i; i <= tail; ++i) {
            EtnaInboxHandler.SavedInclusion memory saved = handler.savedAt(i);
            bytes32 txHash = saved.blanked ? BLANK_TX_HASH : saved.txHash;
            IEtnaInbox.ForcedInclusion memory entry = inbox.getForcedInclusion(uint48(i));
            assertEq(entry.txHash, txHash, "entry hash");
            assertEq(entry.timestamp, saved.timestamp, "entry timestamp");
            assertEq(entry.l1Block, saved.l1Block, "entry L1 block");
            uint256 slot = uint256(keccak256(abi.encode(i, FORCED_INCLUSION_QUEUE_SLOT)));
            assertEq(_word(slot), txHash, "slot 280 word 1");
            assertEq(
                uint256(_word(slot + 1)),
                uint256(saved.timestamp) | (uint256(saved.l1Block) << 48),
                "slot 280 word 2"
            );
        }

        uint256 fee = uint256(FORCED_INCLUSION_FEE_GWEI)
            * (FORCED_INCLUSION_FEE_DOUBLE_THRESHOLD + tail - head)
            / FORCED_INCLUSION_FEE_DOUBLE_THRESHOLD;
        assertEq(inbox.getCurrentForcedInclusionFee(), fee, "fee follows the pending count");
    }

    /// @notice 6. The unused and reserved slots stay zero.
    function invariant_reservedSlotsStayZero() external view {
        _assertModelHeld();
        _assertZero(251, 257);
        _assertZero(259, 267);
        _assertZero(276, 277);
        _assertZero(RESERVED_SLOT_283, RESERVED_SLOT_284);
        _assertZero(RESERVED_SLOT_286, RESERVED_SLOT_289);
        _assertZero(RESERVED_SLOT_291, RESERVED_SLOT_291);
    }

    /// @notice 7. Slot 278 hashes the stored list; the list and `minTotalStake` match the model.
    function invariant_slot278IsTheHashOfTheStoredList() external view {
        _assertModelHeld();
        IEtnaInbox.FallbackKey[] memory stored = inbox.getFallbackKeys();
        assertEq(abi.encode(stored), abi.encode(handler.ghostFallbackKeys()), "the model's list");
        bytes32 hash = keccak256(abi.encode(FALLBACK_KEYS_TAG, stored));
        assertEq(_word(FALLBACK_KEYS_HASH_SLOT), hash, "slot 278 hashes the stored list");
        assertEq(inbox.fallbackKeysHash(), hash, "fallbackKeysHash()");
        assertEq(hash, handler.ghostFallbackKeysHash(), "the model's hash");
        assertEq(uint256(_word(FALLBACK_KEYS_SLOT)), stored.length, "slot 275 length");
        assertEq(uint256(_word(MIN_TOTAL_STAKE_SLOT)), handler.ghostMinTotalStake(), "slot 279");
        assertEq(inbox.minTotalStake(), handler.ghostMinTotalStake(), "minTotalStake()");
    }

    /// @notice 8. Each origin keeps the fallback key hash and slot 282 word of its write time,
    /// whatever key changes and slot 282 rewrites follow.
    function invariant_originsKeepTheirFallbackKeysHashAndSlot282Word() external view {
        _assertModelHeld();
        IEtnaInbox.ForcedInclusionConfig memory current = handler.ghostForcedInclusionConfig();
        assertEq(inbox.forcedInclusionDelay(), current.forcedInclusionDelay, "slot 282 delay");
        assertEq(inbox.maxAnchorAge(), current.maxAnchorAge, "slot 282 maxAnchorAge");
        uint48 generation = inbox.recoveryGeneration();
        for (uint256 g; g <= generation; ++g) {
            IEtnaInbox.Origin memory recorded = handler.originAt(g);
            assertTrue(recorded.fallbackKeysHash != 0, "a written record holds a hash");
            assertTrue(
                recorded.forcedInclusionConfig.forcedInclusionDelay != 0,
                "a written record holds a delay"
            );
            uint256 slot = uint256(keccak256(abi.encode(g, ORIGINS_SLOT)));
            assertEq(_word(slot + 3), recorded.fallbackKeysHash, "slot 290 word 4");
            assertEq(
                uint256(_word(slot + 4)), _configWord(recorded.forcedInclusionConfig), "word 5"
            );
            IEtnaInbox.Origin memory origin = inbox.origins(g);
            assertEq(origin.fallbackKeysHash, recorded.fallbackKeysHash, "fallbackKeysHash");
            assertEq(
                _configWord(origin.forcedInclusionConfig),
                _configWord(recorded.forcedInclusionConfig),
                "forcedInclusionConfig"
            );
        }
    }

    /// @notice 9. The reserved slot 284 stays zero.
    function invariant_slot284StaysZero() external view {
        _assertModelHeld();
        assertEq(_word(RESERVED_SLOT_284), bytes32(0), "slot 284");
    }

    function _assertModelHeld() internal view {
        assertEq(inbox.recoveryNonce(), handler.ghostRecoveryNonce(), "modelled recovery nonce");
        assertEq(uint256(_word(292)), handler.ghostRecoveryNonce(), "slot 292 nonce");
        for (uint8 p; p <= uint8(type(EtnaInboxHandler.Property).max); ++p) {
            EtnaInboxHandler.Property property = EtnaInboxHandler.Property(p);
            assertEq(handler.violations(property), 0, handler.firstViolation(property));
        }
    }

    function _assertRecord(
        uint256 _height,
        IEtnaInbox.Landing memory _record,
        IEtnaInbox.Landing memory _expected
    )
        internal
        view
    {
        assertEq(_record.parentHeight, _expected.parentHeight, "record parentHeight");
        assertEq(_record.generation, _expected.generation, "record generation");
        assertEq(_record.head, _expected.head, "record head");
        assertEq(_record.elHash, _expected.elHash, "record elHash");
        assertEq(_record.cometHash, _expected.cometHash, "record cometHash");
        uint256 slot = uint256(keccak256(abi.encode(_height, LANDINGS_SLOT)));
        assertEq(
            uint256(_word(slot)),
            uint256(_expected.parentHeight) | (uint256(_expected.generation) << 48)
                | (uint256(_expected.head) << 96),
            "slot 285 word 1"
        );
        assertEq(_word(slot + 1), _expected.elHash, "slot 285 word 2");
        assertEq(_word(slot + 2), _expected.cometHash, "slot 285 word 3");
        assertEq(_word(slot + 3), 0, "no slot 285 word 4");
    }

    function _assertOrigin(
        uint256 _generation,
        IEtnaInbox.Origin memory _expected
    )
        internal
        view
    {
        IEtnaInbox.Origin memory origin = inbox.origins(_generation);
        assertEq(origin.startHeight, _expected.startHeight, "origin startHeight");
        assertEq(origin.l1BlockNumber, _expected.l1BlockNumber, "origin l1BlockNumber");
        assertEq(origin.l1Timestamp, _expected.l1Timestamp, "origin l1Timestamp");
        assertEq(origin.fallbackKeysHash, _expected.fallbackKeysHash, "origin fallbackKeysHash");
        assertEq(
            _configWord(origin.forcedInclusionConfig),
            _configWord(_expected.forcedInclusionConfig),
            "origin forcedInclusionConfig"
        );
        uint256 slot = uint256(keccak256(abi.encode(_generation, ORIGINS_SLOT)));
        assertEq(uint256(_word(slot)), _expected.startHeight, "slot 290 word 1");
        assertEq(uint256(_word(slot + 1)), _expected.l1BlockNumber, "slot 290 word 2");
        assertEq(uint256(_word(slot + 2)), _expected.l1Timestamp, "slot 290 word 3");
        assertEq(_word(slot + 3), _expected.fallbackKeysHash, "slot 290 word 4");
        assertEq(
            uint256(_word(slot + 4)),
            _configWord(_expected.forcedInclusionConfig),
            "slot 290 word 5"
        );
    }

    function _configWord(IEtnaInbox.ForcedInclusionConfig memory _config)
        internal
        pure
        returns (uint256)
    {
        return uint256(_config.forcedInclusionDelay) | (uint256(_config.maxAnchorAge) << 48);
    }

    function _assertZero(uint256 _first, uint256 _last) internal view {
        for (uint256 slot = _first; slot <= _last; ++slot) {
            assertEq(_word(slot), bytes32(0), "reserved slot is zero");
        }
    }

    function _word(uint256 _slot) internal view returns (bytes32) {
        return vm.load(inboxProxy, bytes32(_slot));
    }
}
