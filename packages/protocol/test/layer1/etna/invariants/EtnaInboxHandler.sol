// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MockLandProofVerifier } from "../EtnaInboxTestBase.sol";
import { LibEtnaLandStatement } from "../LibEtnaLandStatement.sol";
import { CommonBase } from "forge-std/src/Base.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @title EtnaInboxHandler
/// @notice Drives the Etna Inbox with fuzzed actions and keeps an independent model of the state
/// each action must leave behind.
/// @dev Each landing and recovery is valid or broken in exactly one way; the handler predicts the
/// exact outcome and records a violation on disagreement. The honest chain is a ghost cut table.
contract EtnaInboxHandler is CommonBase {
    // ---------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------

    /// @dev The invariant a recorded violation breaks.
    enum Property {
        Checkpoint,
        Records,
        Generations,
        Fees,
        Queue,
        FallbackKeys
    }

    struct Deployment {
        EtnaInbox inbox;
        SignalService signalService;
        MockLandProofVerifier verifier;
        address owner;
        uint64 l2ChainId;
        uint64 maxBatchBlocks;
        uint64 forcedInclusionFeeInGwei;
        uint64 forcedInclusionFeeDoubleThreshold;
        bytes32 configHash;
        bytes32 genesisBlockHash;
        bytes32 genesisStateRoot;
        IEtnaInbox.FallbackKey[] fallbackKeys;
        uint256 minTotalStake;
        IEtnaInbox.ForcedInclusionConfig forcedInclusionConfig;
        /// @dev The keys `setFallbackKeys` draws from, sorted as the Inbox requires.
        IEtnaInbox.FallbackKey[] keyPool;
    }

    /// @dev The honest chain at a height.
    struct Cut {
        bytes32 elHash;
        bytes32 cometHash;
        uint48 head;
        bytes32 stateRoot;
    }

    struct SavedInclusion {
        bytes32 txHash;
        uint48 timestamp;
        uint48 l1Block;
        bool blanked;
    }

    struct LandAttempt {
        uint256 defect;
        uint256 c;
        uint256 startHeight;
        uint48 head;
        uint48 tail;
        address lander;
        IEtnaInbox.LandInput input;
        bytes32[] leaves;
        bytes32[] blobHashes;
        bytes32 referenceHash;
        Cut[] newCuts;
        bytes expectedError;
    }

    struct RecoveryAttempt {
        uint256 defect;
        address caller;
        uint48 expectedGeneration;
        uint256 expectedC;
        uint256 expectedNonce;
        uint256 validUntil;
        uint256[] fiToClear;
        bytes expectedError;
    }

    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------

    /// @dev Height step; 1 since a landing may end at any height above the checkpoint.
    uint256 internal constant K = 1;

    /// @dev Landing defects.
    uint256 internal constant VALID = 0;
    uint256 internal constant ALREADY_SETTLED = 1;
    uint256 internal constant OUT_OF_RANGE = 2;
    uint256 internal constant TOO_LONG = 3;
    uint256 internal constant MISSING_ORIGIN = 4;
    uint256 internal constant LEAF_COUNT = 5;
    uint256 internal constant FRONTIER_LEAF = 6;
    uint256 internal constant HEAD_BOUND = 7;
    uint256 internal constant REFERENCE = 8;
    uint256 internal constant BLOB_COUNT = 9;
    uint256 internal constant INTERIOR_LEAF = 10;
    uint256 internal constant FALSE_INPUT = 11;
    uint256 internal constant REJECTED_PROOF = 12;
    uint256 internal constant LAND_MODES = 13;

    /// @dev Recovery defects.
    uint256 internal constant NOT_OWNER = 1;
    uint256 internal constant GENERATION_MISMATCH = 2;
    uint256 internal constant CHECKPOINT_MISMATCH = 3;
    uint256 internal constant FI_UNSORTED = 4;
    uint256 internal constant FI_OUT_OF_RANGE = 5;
    uint256 internal constant NONCE_MISMATCH = 6;
    uint256 internal constant AUTHORIZATION_EXPIRED = 7;
    uint256 internal constant RECOVERY_MODES = 8;

    /// @dev The EIP-2935 history storage contract and its runtime code.
    address internal constant HISTORY_STORAGE = 0x0000F90827F1C53a10cb7A02335B175320002935;
    bytes internal constant HISTORY_STORAGE_CODE = hex"3373fffffffffffffffffffffffffffffffffffffffe"
        hex"14604657602036036042575f35600143038111"
        hex"604257611fff81430311604257611fff9006545f5260205ff35b5f5ffd5b5f35611fff60014303065500";
    uint256 internal constant HISTORY_SERVE_WINDOW = 8191;

    bytes internal constant PROOF = "etna proof";
    uint256 internal constant MAX_TX_BYTES = 8192;
    uint256 internal constant MAX_BLOBS = 6;
    uint256 internal constant HEIGHT_LIMIT = 2 ** 48;
    bytes32 internal constant BLANK_TX_HASH = keccak256("");
    bytes32 internal constant FALLBACK_KEYS_TAG = bytes32("ETNA_FALLBACK_KEYS_V1");

    // ---------------------------------------------------------------
    // Configuration
    // ---------------------------------------------------------------

    EtnaInbox public immutable inbox;
    SignalService public immutable signalService;
    MockLandProofVerifier public immutable verifier;
    address public immutable owner;
    uint64 public immutable l2ChainId;
    uint64 public immutable forcedInclusionFeeInGwei;
    uint64 public immutable forcedInclusionFeeDoubleThreshold;
    bytes32 public immutable configHash;
    /// @dev The longest `h - p`.
    uint256 public immutable maxSpan;

    address[] internal _senders;
    address[] internal _landers;
    address internal immutable _sweeper;
    IEtnaInbox.FallbackKey[] internal _keyPool;

    // ---------------------------------------------------------------
    // Ghost state
    // ---------------------------------------------------------------

    /// @dev Every landed checkpoint height in order, genesis first.
    uint256[] internal _checkpoints;
    mapping(uint256 height => IEtnaInbox.Landing) internal _records;
    /// @dev The honest chain at every settled height.
    mapping(uint256 height => Cut) internal _cuts;

    uint48 public ghostGeneration;
    uint256 public ghostRecoveryNonce;
    mapping(uint256 generation => IEtnaInbox.Origin) internal _origins;
    /// @dev Slot 282, which only an Inbox upgrade rewrites.
    IEtnaInbox.ForcedInclusionConfig internal _forcedInclusionConfig;

    IEtnaInbox.FallbackKey[] internal _fallbackKeys;
    bytes32 public ghostFallbackKeysHash;
    uint256 public ghostMinTotalStake;

    uint48 public ghostHead;
    uint48 public ghostTail;
    mapping(uint256 index => SavedInclusion) internal _saved;

    /// @dev In wei.
    uint256 public feesCharged;
    uint256 public forcedEther;
    uint256 public swept;

    mapping(Property => uint256) public violations;
    mapping(Property => string) public firstViolation;

    // ---------------------------------------------------------------
    // Statistics
    // ---------------------------------------------------------------

    uint256 public saves;
    uint256 public rejectedSaves;
    uint256 public landings;
    uint256 public landingsBelowCheckpoint;
    uint256 public landingsFromForeignOrigin;
    /// @dev Landings from an origin an earlier generation wrote, below a current checkpoint.
    uint256 public overlapsFromForeignOrigin;
    uint256 public consumed;
    mapping(uint256 defect => uint256) public rejectedLandings;
    uint256 public recoveries;
    uint256 public blanked;
    mapping(uint256 defect => uint256) public rejectedRecoveries;
    uint256 public sweeps;
    uint256 public forcedTransfers;
    uint256 public fallbackKeyUpdates;
    uint256 public minTotalStakeUpdates;
    uint256 public forcedInclusionConfigRewrites;

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @dev Must run in the block of the Inbox's `init`: generation 0's origin is this block.
    constructor(Deployment memory _deployment) {
        inbox = _deployment.inbox;
        signalService = _deployment.signalService;
        verifier = _deployment.verifier;
        owner = _deployment.owner;
        l2ChainId = _deployment.l2ChainId;
        forcedInclusionFeeInGwei = _deployment.forcedInclusionFeeInGwei;
        forcedInclusionFeeDoubleThreshold = _deployment.forcedInclusionFeeDoubleThreshold;
        configHash = _deployment.configHash;
        maxSpan = _deployment.maxBatchBlocks / K * K;

        for (uint256 i; i < 3; ++i) {
            _senders.push(vm.addr(0xe7a5e0 + i));
            vm.deal(_senders[i], 1_000_000 ether);
        }
        for (uint256 i; i < 2; ++i) {
            _landers.push(vm.addr(0xe7a1a0 + i));
        }
        _sweeper = vm.addr(0xe7a5ee);
        for (uint256 i; i < _deployment.keyPool.length; ++i) {
            _keyPool.push(_deployment.keyPool[i]);
        }
        _storeGhostFallbackKeys(_deployment.fallbackKeys);
        ghostMinTotalStake = _deployment.minTotalStake;
        _forcedInclusionConfig = _deployment.forcedInclusionConfig;

        _checkpoints.push(0);
        _records[0].elHash = _deployment.genesisBlockHash;
        _cuts[0] = Cut({
            elHash: _deployment.genesisBlockHash,
            cometHash: 0,
            head: 0,
            stateRoot: _deployment.genesisStateRoot
        });
        _origins[0] = IEtnaInbox.Origin({
            startHeight: 0,
            l1BlockNumber: block.number,
            l1Timestamp: block.timestamp,
            fallbackKeysHash: ghostFallbackKeysHash,
            forcedInclusionConfig: _forcedInclusionConfig
        });
    }

    // ---------------------------------------------------------------
    // Fuzzed actions
    // ---------------------------------------------------------------

    /// @notice Saves one to four forced transactions; bursts let the queue hold more pending
    /// entries than one landing may consume.
    function saveForcedInclusion(uint256 _seed) external {
        uint256 burst = 1 + _rand(_seed, "burst") % 4;
        for (uint256 i; i < burst; ++i) {
            _save(_rand(_seed, i));
        }
    }

    /// @notice Lands the honest chain from an origin of the current generation; about one call
    /// in three is broken in exactly one way instead.
    function land(uint256 _seed) external {
        LandAttempt memory attempt;
        attempt.c = _checkpoints[_checkpoints.length - 1];
        attempt.startHeight = _origins[ghostGeneration].startHeight;
        (attempt.head, attempt.tail) = (ghostHead, ghostTail);
        attempt.lander = _landers[_rand(_seed, "lander") % _landers.length];
        attempt.defect =
            _rand(_seed, "mode") % 3 == 0 ? 1 + _rand(_seed, "defect") % (LAND_MODES - 1) : VALID;

        _shapeLanding(attempt, _seed);
        bytes32 statement = _honestStatement(attempt);
        if (!_breakLanding(attempt, _rand(_seed, "break"))) {
            // The state cannot express the drawn defect; a leaf count is always breakable.
            attempt.defect = LEAF_COUNT;
            _breakLanding(attempt, _rand(_seed, "break"));
        }

        // The mock accepts only the honest statement.
        verifier.setExpectedStatementHash(statement);
        verifier.setRejects(attempt.defect == REJECTED_PROOF);
        _submitLanding(attempt);
        verifier.setRejects(false);
        verifier.setExpectedStatementHash(0);
    }

    /// @notice The owner recovers, blanking a few pending forced inclusions. About two calls in
    /// three are broken instead, so generations last long enough to span several checkpoints.
    function recover(uint256 _seed) external {
        RecoveryAttempt memory attempt;
        attempt.caller = owner;
        attempt.expectedGeneration = ghostGeneration;
        attempt.expectedC = _checkpoints[_checkpoints.length - 1];
        attempt.expectedNonce = ghostRecoveryNonce;
        attempt.validUntil = block.timestamp;
        attempt.fiToClear = _validFiToClear(_rand(_seed, "fiToClear"));
        attempt.defect = _rand(_seed, "mode") % 3 != 0
            ? 1 + _rand(_seed, "defect") % (RECOVERY_MODES - 1)
            : VALID;
        if (!_breakRecovery(attempt, _rand(_seed, "break"))) {
            // The queue cannot express the drawn defect; a generation is always mismatchable.
            attempt.defect = GENERATION_MISMATCH;
            _breakRecovery(attempt, _rand(_seed, "break"));
        }

        vm.prank(attempt.caller);
        try inbox.recover(
            attempt.expectedGeneration,
            attempt.expectedC,
            attempt.expectedNonce,
            attempt.validUntil,
            attempt.fiToClear,
            0
        ) {
            if (attempt.expectedError.length != 0) {
                _violate(Property.Generations, "a recovery the model rejects was accepted");
                return;
            }
            _recordRecovery(attempt);
        } catch (bytes memory reason) {
            _checkRevert(Property.Generations, attempt.expectedError, reason, "recover");
            ++rejectedRecoveries[attempt.defect];
        }
    }

    /// @notice Exercises explicit revocation independently of generation and settlement.
    function invalidateRecoveryNonce(uint256 _seed) external {
        bool valid = _seed % 3 != 0;
        uint256 expected = valid ? ghostRecoveryNonce : ghostRecoveryNonce + 1;
        vm.prank(owner);
        try inbox.invalidateRecoveryNonce(expected) {
            if (!valid) _violate(Property.Generations, "stale nonce invalidation accepted");
            else ++ghostRecoveryNonce;
        } catch (bytes memory reason) {
            _checkRevert(
                Property.Generations,
                valid
                    ? bytes("")
                    : abi.encodeWithSelector(IEtnaInbox.RecoveryNonceMismatch.selector),
                reason,
                "invalidateRecoveryNonce"
            );
        }
    }

    /// @notice The owner sets a nonempty subset of the sorted key pool as the fallback keys.
    function setFallbackKeys(uint256 _seed) external {
        uint256 mask = 1 + _seed % (2 ** _keyPool.length - 1);
        uint256 count;
        for (uint256 i; i < _keyPool.length; ++i) {
            count += (mask >> i) & 1;
        }
        IEtnaInbox.FallbackKey[] memory keys = new IEtnaInbox.FallbackKey[](count);
        uint256 n;
        for (uint256 i; i < _keyPool.length; ++i) {
            if ((mask >> i) & 1 == 1) keys[n++] = _keyPool[i];
        }

        vm.prank(owner);
        try inbox.setFallbackKeys(keys) {
            _storeGhostFallbackKeys(keys);
            ++fallbackKeyUpdates;
        } catch (bytes memory reason) {
            _checkRevert(Property.FallbackKeys, "", reason, "setFallbackKeys");
        }
    }

    /// @notice The owner sets `minTotalStake` to any value.
    function setMinTotalStake(uint256 _value) external {
        vm.prank(owner);
        try inbox.setMinTotalStake(_value) {
            ghostMinTotalStake = _value;
            ++minTotalStakeUpdates;
        } catch (bytes memory reason) {
            _checkRevert(Property.FallbackKeys, "", reason, "setMinTotalStake");
        }
    }

    /// @notice Models an Inbox upgrade rewriting slot 282 with values `init` would accept.
    function rewriteForcedInclusionConfig(uint256 _seed) external {
        IEtnaInbox.ForcedInclusionConfig memory config = IEtnaInbox.ForcedInclusionConfig({
            forcedInclusionDelay: uint48(1 + _seed % type(uint48).max),
            maxAnchorAge: uint48(1152 + (_seed >> 48) % (uint256(type(uint48).max) - 1151))
        });
        vm.store(
            address(inbox),
            bytes32(uint256(282)),
            bytes32(uint256(config.forcedInclusionDelay) | (uint256(config.maxAnchorAge) << 48))
        );
        _forcedInclusionConfig = config;
        ++forcedInclusionConfigRewrites;
    }

    /// @notice Anyone sweeps the Inbox's whole balance to the treasury.
    function sweep() external {
        uint256 amount = address(inbox).balance;
        vm.prank(_sweeper);
        try inbox.sweepProtocolFees() {
            swept += amount;
            ++sweeps;
        } catch (bytes memory reason) {
            _checkRevert(Property.Fees, "", reason, "sweepProtocolFees");
        }
    }

    /// @notice Force-sends up to 10 ether into the Inbox without a call.
    function forceEther(uint256 _seed) external {
        uint256 amount = _seed % 10 ether;
        vm.deal(address(inbox), address(inbox).balance + amount);
        forcedEther += amount;
        ++forcedTransfers;
    }

    /// @notice Advances the L1 block and time.
    function advanceBlocks(uint256 _seed) external {
        uint256 mode = _seed % 4;
        uint256 blocks;
        if (mode == 1) blocks = 1;
        else if (mode == 2) blocks = 1 + (_seed >> 2) % 12;
        else if (mode == 3) blocks = 13 + (_seed >> 2) % 400;
        vm.roll(block.number + blocks);
        vm.warp(block.timestamp + 12 * blocks);
    }

    // ---------------------------------------------------------------
    // Views for the invariants
    // ---------------------------------------------------------------

    function checkpointCount() external view returns (uint256) {
        return _checkpoints.length;
    }

    function checkpointAt(uint256 _index) external view returns (uint256) {
        return _checkpoints[_index];
    }

    function recordAt(uint256 _height) external view returns (IEtnaInbox.Landing memory) {
        return _records[_height];
    }

    function cutAt(uint256 _height) external view returns (Cut memory) {
        return _cuts[_height];
    }

    function originAt(uint256 _generation) external view returns (IEtnaInbox.Origin memory) {
        return _origins[_generation];
    }

    function ghostForcedInclusionConfig()
        external
        view
        returns (IEtnaInbox.ForcedInclusionConfig memory)
    {
        return _forcedInclusionConfig;
    }

    function savedAt(uint256 _index) external view returns (SavedInclusion memory) {
        return _saved[_index];
    }

    function ghostFallbackKeys() external view returns (IEtnaInbox.FallbackKey[] memory) {
        return _fallbackKeys;
    }

    // ---------------------------------------------------------------
    // Saves
    // ---------------------------------------------------------------

    function _save(uint256 _seed) internal {
        address sender = _senders[_rand(_seed, "sender") % _senders.length];
        bytes memory txBytes = _txBytes(_rand(_seed, "length"));
        uint64 fee = _expectedFee();
        if (inbox.getCurrentForcedInclusionFee() != fee) {
            _violate(Property.Fees, "the fee is not base * (threshold + pending) / threshold");
        }
        uint256 required = uint256(fee) * 1 gwei;
        uint256 valueSeed = _rand(_seed, "value");
        uint256 value = required + (valueSeed >> 3) % 1 ether;
        bytes memory expected;
        if (valueSeed % 8 == 1) value = required;
        if (valueSeed % 8 == 0) {
            value = required - 1 - (valueSeed >> 3) % required;
            expected = abi.encodeWithSelector(IEtnaInbox.InsufficientFee.selector);
        }
        if (txBytes.length > MAX_TX_BYTES) {
            expected = abi.encodeWithSelector(IEtnaInbox.ForcedTransactionTooLarge.selector);
        }
        uint256 senderBefore = sender.balance;

        vm.prank(sender);
        try inbox.saveForcedInclusion{ value: value }(txBytes) {
            if (expected.length != 0) {
                _violate(Property.Queue, "a save the model rejects was accepted");
                return;
            }
            if (senderBefore - sender.balance != required) {
                _violate(Property.Fees, "the sender paid other than the fee");
            }
            _saved[ghostTail] = SavedInclusion({
                txHash: keccak256(txBytes),
                timestamp: uint48(block.timestamp),
                l1Block: uint48(block.number),
                blanked: false
            });
            ++ghostTail;
            feesCharged += required;
            ++saves;
        } catch (bytes memory reason) {
            _checkRevert(Property.Queue, expected, reason, "saveForcedInclusion");
            if (sender.balance != senderBefore) {
                _violate(Property.Fees, "a rejected save moved the sender's ETH");
            }
            ++rejectedSaves;
        }
    }

    function _expectedFee() internal view returns (uint64) {
        uint256 pending = uint256(ghostTail) - ghostHead;
        uint256 fee = uint256(forcedInclusionFeeInGwei)
            * (uint256(forcedInclusionFeeDoubleThreshold) + pending)
            / forcedInclusionFeeDoubleThreshold;
        return fee > type(uint64).max ? type(uint64).max : uint64(fee);
    }

    function _txBytes(uint256 _seed) internal pure returns (bytes memory txBytes_) {
        uint256 mode = _seed % 8;
        uint256 length;
        if (mode == 1) length = MAX_TX_BYTES;
        else if (mode == 2) length = MAX_TX_BYTES + 1 + (_seed >> 3) % 64;
        else if (mode < 6 && mode != 0) length = (_seed >> 3) % 256;
        else if (mode >= 6) length = (_seed >> 3) % (MAX_TX_BYTES + 1);
        txBytes_ = new bytes(length);
        bytes32 word = keccak256(abi.encode(_seed));
        for (uint256 i; i < length; i += 32) {
            uint256 rest = length - i;
            bytes32 chunk = rest >= 32 ? word : word & ~bytes32(type(uint256).max >> (8 * rest));
            assembly {
                mstore(add(add(txBytes_, 32), i), chunk)
            }
            word = keccak256(abi.encode(word));
        }
    }

    // ---------------------------------------------------------------
    // Landings
    // ---------------------------------------------------------------

    /// @dev Draws the honest landing.
    function _shapeLanding(LandAttempt memory _attempt, uint256 _seed) internal {
        uint256 c = _attempt.c;
        // A frontier leaf exists, and the head bound h - c differs from h - p, only with p < c;
        // a one-step batch leaves the most pending entries above the bound.
        bool headBound = _attempt.defect == HEAD_BOUND;
        uint256 p = _pickOrigin(
            _rand(_seed, "origin"),
            c,
            _attempt.startHeight,
            headBound || _attempt.defect == FRONTIER_LEAF
        );
        uint256 h = c + (headBound ? K : K * (1 + _rand(_seed, "height") % ((p + maxSpan - c) / K)));
        uint256 room = _min(_attempt.tail - _attempt.head, h - c);
        uint256 headSeed = _rand(_seed, "head");
        uint256 headAfter =
            _attempt.head + (headSeed % 3 == 0 ? room : (headSeed >> 2) % (room + 1));

        _attempt.newCuts = new Cut[]((h - c) / K);
        for (uint256 i; i < _attempt.newCuts.length; ++i) {
            _attempt.newCuts[i] = _newCut(c + K * (i + 1), c, _attempt.head, headAfter);
        }
        _attempt.leaves = new bytes32[]((h - p) / K - 1);
        for (uint256 i; i < _attempt.leaves.length; ++i) {
            uint256 x = p + K * (i + 1);
            Cut memory cut = _cutAt(_attempt, x);
            _attempt.leaves[i] =
                LibEtnaLandStatement.cutLeaf(x, cut.elHash, cut.cometHash, cut.head);
        }

        Cut memory last = _attempt.newCuts[_attempt.newCuts.length - 1];
        uint256 referenceNumber;
        (referenceNumber, _attempt.referenceHash) = _plantReference(_rand(_seed, "reference"));
        _attempt.input = IEtnaInbox.LandInput({
            parentHeight: p,
            lastHeight: h,
            lastBlockHash: last.elHash,
            lastCometHash: last.cometHash,
            lastStateRoot: last.stateRoot,
            l1ReferenceBlockNumber: referenceNumber,
            forcedInclusionHead: headAfter
        });
        _attempt.blobHashes = _blobHashes(1 + _rand(_seed, "blobs") % MAX_BLOBS, _seed);
    }

    /// @dev An origin of the current generation within `maxSpan` of `c + K`. Every checkpoint at
    /// or above the start height is the origin or was landed in the current generation.
    function _pickOrigin(
        uint256 _seed,
        uint256 _c,
        uint256 _startHeight,
        bool _belowC
    )
        internal
        view
        returns (uint256)
    {
        uint256 lowest = _c + K > maxSpan ? _c + K - maxSpan : 0;
        if (lowest < _startHeight) lowest = _startHeight;
        if (_seed % 4 == 0 && _startHeight >= lowest && (!_belowC || _startHeight < _c)) {
            return _startHeight;
        }
        uint256 n = _checkpoints.length;
        uint256 reachable;
        while (reachable < n && _checkpoints[n - 1 - reachable] >= lowest) {
            ++reachable;
        }
        if (_belowC && reachable > 1) return _checkpoints[n - 2 - (_seed >> 2) % (reachable - 1)];
        return _checkpoints[n - 1 - (_seed >> 2) % reachable];
    }

    /// @dev Hashes differ per generation; the cursor advances at most once per block.
    function _newCut(
        uint256 _x,
        uint256 _c,
        uint256 _head,
        uint256 _headAfter
    )
        internal
        view
        returns (Cut memory)
    {
        return Cut({
            elHash: keccak256(abi.encode("etna el", ghostGeneration, _x)),
            cometHash: keccak256(abi.encode("etna comet", ghostGeneration, _x)),
            head: uint48(_min(_headAfter, _head + (_x - _c))),
            stateRoot: keccak256(abi.encode("etna state", ghostGeneration, _x))
        });
    }

    /// @dev A copy of the honest cut at `_x`: settled at or below c, drawn by this attempt above.
    function _cutAt(
        LandAttempt memory _attempt,
        uint256 _x
    )
        internal
        view
        returns (Cut memory)
    {
        if (_x <= _attempt.c) return _cuts[_x];
        Cut memory drawn = _attempt.newCuts[(_x - _attempt.c) / K - 1];
        return Cut({
            elHash: drawn.elHash,
            cometHash: drawn.cometHash,
            head: drawn.head,
            stateRoot: drawn.stateRoot
        });
    }

    /// @dev The statement the honest landing proves, built from the model only.
    function _honestStatement(LandAttempt memory _attempt) internal returns (bytes32) {
        IEtnaInbox.LandInput memory input = _attempt.input;
        bytes memory preimage = LibEtnaLandStatement.statement(
            LibEtnaLandStatement.Context({
                l2ChainId: l2ChainId,
                inbox: address(inbox),
                generation: ghostGeneration,
                configHash: configHash
            }),
            input,
            _records[input.parentHeight],
            _attempt.referenceHash,
            _attempt.blobHashes,
            LibEtnaLandStatement.cutHash(
                ghostGeneration, input.parentHeight, input.lastHeight, _attempt.leaves
            )
        );
        if (preimage.length != 608) _violate(Property.Checkpoint, "the statement is not 19 words");
        return keccak256(preimage);
    }

    /// @dev Returns false if the state cannot express the defect. Each break leaves the earlier
    /// checks passing, so the predicted error is the first one the Inbox raises.
    function _breakLanding(
        LandAttempt memory _attempt,
        uint256 _seed
    )
        internal
        returns (bool)
    {
        uint256 defect = _attempt.defect;
        IEtnaInbox.LandInput memory input = _attempt.input;
        uint256 c = _attempt.c;
        bytes4 selector;
        if (defect == VALID) {
            return true;
        } else if (defect == ALREADY_SETTLED) {
            input.lastHeight = c - K * (_seed % (c / K + 1));
            selector = IEtnaInbox.AlreadySettled.selector;
        } else if (defect == OUT_OF_RANGE) {
            _breakRange(_attempt, _seed);
            selector = IEtnaInbox.InvalidRange.selector;
        } else if (defect == TOO_LONG) {
            input.lastHeight = input.parentHeight + maxSpan + K * (1 + _seed % 3);
            selector = IEtnaInbox.BatchTooLarge.selector;
        } else if (defect == MISSING_ORIGIN) {
            if (!_breakOrigin(_attempt, _seed)) return false;
            selector = IEtnaInbox.MissingOrigin.selector;
        } else if (defect == LEAF_COUNT) {
            _breakLeafCount(_attempt, _seed);
            selector = IEtnaInbox.LeafCountMismatch.selector;
        } else if (defect == FRONTIER_LEAF) {
            if (c == input.parentHeight) return false;
            _breakLeaf(_attempt, (c - input.parentHeight) / K - 1, _seed);
            selector = IEtnaInbox.FrontierLeafMismatch.selector;
        } else if (defect == HEAD_BOUND) {
            _breakHead(_attempt, _seed);
            selector = IEtnaInbox.InvalidForcedInclusionHead.selector;
        } else if (defect == REFERENCE) {
            input.l1ReferenceBlockNumber = _breakReference(_seed);
            selector = IEtnaInbox.ReferenceBlockUnavailable.selector;
        } else if (defect == BLOB_COUNT) {
            _attempt.blobHashes = _blobHashes(_seed % 2 == 0 ? 0 : MAX_BLOBS + 1, _seed);
            selector = IEtnaInbox.InvalidBlobCount.selector;
        } else if (defect == INTERIOR_LEAF) {
            if (!_breakInteriorLeaf(_attempt, _seed)) return false;
            selector = MockLandProofVerifier.ProofRejected.selector;
        } else if (defect == FALSE_INPUT) {
            _breakInput(input, _seed);
            selector = MockLandProofVerifier.ProofRejected.selector;
        } else {
            selector = MockLandProofVerifier.ProofRejected.selector;
        }
        _attempt.expectedError = abi.encodeWithSelector(selector);
        return true;
    }

    function _breakRange(LandAttempt memory _attempt, uint256 _seed) internal view {
        IEtnaInbox.LandInput memory input = _attempt.input;
        uint256 mode = _seed % 3;
        if (mode == 1 && _attempt.startHeight != 0) {
            uint256 below;
            while (_checkpoints[below] < _attempt.startHeight) {
                ++below;
            }
            input.parentHeight = _checkpoints[(_seed >> 2) % below];
        } else if (mode == 2) {
            input.lastHeight = HEIGHT_LIMIT + K * ((_seed >> 2) % 3);
        } else {
            input.parentHeight = _attempt.c + K * (1 + (_seed >> 2) % 3);
        }
    }

    /// @dev Moves p to a reachable current-generation height with no record; false if none.
    function _breakOrigin(
        LandAttempt memory _attempt,
        uint256 _seed
    )
        internal
        view
        returns (bool)
    {
        IEtnaInbox.LandInput memory input = _attempt.input;
        uint256 lowest = input.lastHeight > maxSpan ? input.lastHeight - maxSpan : 0;
        if (lowest < _attempt.startHeight) lowest = _attempt.startHeight;
        uint256 candidates;
        for (uint256 x = lowest; x <= _attempt.c; x += K) {
            if (_records[x].elHash == 0) ++candidates;
        }
        if (candidates == 0) return false;
        uint256 pick = _seed % candidates;
        for (uint256 x = lowest; x <= _attempt.c; x += K) {
            if (_records[x].elHash != 0) continue;
            if (pick == 0) {
                input.parentHeight = x;
                return true;
            }
            --pick;
        }
        return false;
    }

    function _breakLeafCount(LandAttempt memory _attempt, uint256 _seed) internal pure {
        bytes32[] memory leaves = _attempt.leaves;
        uint256 length = leaves.length;
        if (_seed % 2 == 0 && length != 0) {
            assembly {
                mstore(leaves, sub(length, 1))
            }
            return;
        }
        bytes32[] memory longer = new bytes32[](length + 1);
        for (uint256 i; i < length; ++i) {
            longer[i] = leaves[i];
        }
        longer[length] = keccak256(abi.encode("etna extra leaf", _seed));
        _attempt.leaves = longer;
    }

    function _breakLeaf(
        LandAttempt memory _attempt,
        uint256 _index,
        uint256 _seed
    )
        internal
        view
    {
        uint256 x = _attempt.input.parentHeight + K * (_index + 1);
        Cut memory cut = _cutAt(_attempt, x);
        uint256 mode = _seed % 4;
        if (mode == 0) x += 1 + (_seed >> 2) % 5;
        else if (mode == 1) cut.elHash = keccak256(abi.encode(cut.elHash));
        else if (mode == 2) cut.cometHash = keccak256(abi.encode(cut.cometHash));
        else cut.head += 1;
        _attempt.leaves[_index] =
            LibEtnaLandStatement.cutLeaf(x, cut.elHash, cut.cometHash, cut.head);
    }

    /// @dev Breaks a leaf other than the one at c (which the Inbox checks); false if none.
    function _breakInteriorLeaf(
        LandAttempt memory _attempt,
        uint256 _seed
    )
        internal
        view
        returns (bool)
    {
        uint256 length = _attempt.leaves.length;
        uint256 p = _attempt.input.parentHeight;
        bool frontier = _attempt.c > p;
        if (length == 0 || (frontier && length == 1)) return false;
        uint256 index = _seed % length;
        if (frontier && index == (_attempt.c - p) / K - 1) index = (index + 1) % length;
        _breakLeaf(_attempt, index, _seed >> 8);
        return true;
    }

    function _breakHead(LandAttempt memory _attempt, uint256 _seed) internal pure {
        uint256 head = _attempt.head;
        uint256 tail = _attempt.tail;
        uint256 blocks = _attempt.input.lastHeight - _attempt.c;
        uint256 mode = _seed % 3;
        uint256 headAfter;
        if (mode == 1 && head != 0) {
            headAfter = (_seed >> 2) % head;
        } else if (mode == 2 && tail - head > blocks) {
            headAfter = head + blocks + 1;
            if ((_seed >> 2) % 2 == 0) headAfter += (_seed >> 3) % (tail - head - blocks);
        } else {
            headAfter = tail + 1 + (_seed >> 2) % 3;
        }
        _attempt.input.forcedInclusionHead = headAfter;
    }

    function _breakReference(uint256 _seed) internal returns (uint256 number_) {
        uint256 mode = _seed % 4;
        if (mode == 0) {
            number_ = block.number + (_seed >> 2) % 3;
        } else if (mode == 1) {
            number_ = block.number - HISTORY_SERVE_WINDOW - 1 - (_seed >> 2) % 64;
        } else if (mode == 2) {
            number_ = block.number - 1 - (_seed >> 2) % 256;
            vm.setBlockhash(number_, 0);
        } else {
            number_ = block.number - 257 - (_seed >> 2) % (HISTORY_SERVE_WINDOW - 256);
            vm.etch(HISTORY_STORAGE, HISTORY_STORAGE_CODE);
            vm.store(HISTORY_STORAGE, bytes32(number_ % HISTORY_SERVE_WINDOW), 0);
        }
    }

    function _breakInput(IEtnaInbox.LandInput memory _input, uint256 _seed) internal pure {
        if (_seed % 2 == 0) _input.lastStateRoot = keccak256(abi.encode(_input.lastStateRoot));
        else _input.lastCometHash = keccak256(abi.encode(_input.lastCometHash));
    }

    function _submitLanding(LandAttempt memory _attempt) internal {
        uint256 landerBefore = _attempt.lander.balance;
        vm.blobhashes(_attempt.blobHashes);
        vm.prank(_attempt.lander);
        try inbox.land(_attempt.input, _attempt.leaves, PROOF) {
            if (_attempt.expectedError.length != 0) {
                _violate(Property.Checkpoint, "a landing the model rejects was accepted");
            } else {
                _recordLanding(_attempt);
            }
        } catch (bytes memory reason) {
            _checkRevert(Property.Checkpoint, _attempt.expectedError, reason, "land");
            _checkNothingSaved(_attempt);
        }
        if (_attempt.lander.balance != landerBefore) {
            _violate(Property.Fees, "a landing moved the lander's ETH");
        }
    }

    function _recordLanding(LandAttempt memory _attempt) internal {
        IEtnaInbox.LandInput memory input = _attempt.input;
        uint256 p = input.parentHeight;
        if (p < _attempt.c) ++landingsBelowCheckpoint;
        if (_records[p].generation != ghostGeneration) {
            ++landingsFromForeignOrigin;
            if (p < _attempt.c) ++overlapsFromForeignOrigin;
        }

        for (uint256 i; i < _attempt.newCuts.length; ++i) {
            _cuts[_attempt.c + K * (i + 1)] = _attempt.newCuts[i];
        }
        _records[input.lastHeight] = IEtnaInbox.Landing({
            parentHeight: uint48(_attempt.c),
            generation: ghostGeneration,
            head: uint48(input.forcedInclusionHead),
            elHash: input.lastBlockHash,
            cometHash: input.lastCometHash
        });
        _checkpoints.push(input.lastHeight);
        ghostHead = uint48(input.forcedInclusionHead);
        consumed += input.forcedInclusionHead - _attempt.head;
        ++landings;
    }

    /// @dev The invariants check every other slot.
    function _checkNothingSaved(LandAttempt memory _attempt) internal {
        ++rejectedLandings[_attempt.defect];
        uint256 h = _attempt.input.lastHeight;
        if (h <= _attempt.c || h >= HEIGHT_LIMIT) return;
        try signalService.getCheckpoint(uint48(h)) {
            _violate(Property.Checkpoint, "a rejected landing saved a SignalService checkpoint");
        } catch { }
    }

    /// @dev Plants a non-zero hash for a past L1 block via `blockhash` or EIP-2935.
    function _plantReference(uint256 _seed) internal returns (uint256 number_, bytes32 hash_) {
        bool history = _seed % 4 == 0;
        uint256 age =
            history ? 257 + (_seed >> 2) % (HISTORY_SERVE_WINDOW - 256) : 1 + (_seed >> 2) % 256;
        number_ = block.number - age;
        hash_ = keccak256(abi.encode("etna l1 block", number_, _seed));
        if (history) {
            vm.etch(HISTORY_STORAGE, HISTORY_STORAGE_CODE);
            vm.store(HISTORY_STORAGE, bytes32(number_ % HISTORY_SERVE_WINDOW), hash_);
        } else {
            vm.setBlockhash(number_, hash_);
        }
    }

    function _blobHashes(
        uint256 _count,
        uint256 _seed
    )
        internal
        pure
        returns (bytes32[] memory hashes_)
    {
        hashes_ = new bytes32[](_count);
        for (uint256 i; i < _count; ++i) {
            hashes_[i] = bytes32(
                (uint256(1) << 248) | (uint256(keccak256(abi.encode("etna blob", _seed, i))) >> 8)
            );
        }
    }

    // ---------------------------------------------------------------
    // Recoveries
    // ---------------------------------------------------------------

    function _validFiToClear(uint256 _seed) internal view returns (uint256[] memory list_) {
        uint256 pending = ghostTail - ghostHead;
        if (pending == 0 || _seed % 4 == 0) return new uint256[](0);
        list_ = new uint256[](1 + (_seed >> 2) % _min(pending, 3));
        uint256 next = ghostHead + (_seed >> 8) % pending;
        uint256 n;
        while (n < list_.length && next < ghostTail) {
            list_[n] = next;
            next += 1 + (_seed >> (16 + 2 * n)) % 3;
            ++n;
        }
        assembly {
            mstore(list_, n)
        }
    }

    /// @dev Returns false if the queue cannot express the defect.
    function _breakRecovery(
        RecoveryAttempt memory _attempt,
        uint256 _seed
    )
        internal
        view
        returns (bool)
    {
        uint256 defect = _attempt.defect;
        if (defect == VALID) return true;
        if (defect == NOT_OWNER) {
            _attempt.caller = _landers[_seed % _landers.length];
            _attempt.expectedError =
                abi.encodeWithSignature("Error(string)", "Ownable: caller is not the owner");
            return true;
        }
        bytes4 selector;
        if (defect == GENERATION_MISMATCH) {
            _attempt.expectedGeneration = _seed % 2 == 0 || ghostGeneration == 0
                ? ghostGeneration + 1 + uint48((_seed >> 1) % 3)
                : uint48((_seed >> 1) % ghostGeneration);
            selector = IEtnaInbox.GenerationMismatch.selector;
        } else if (defect == CHECKPOINT_MISMATCH) {
            uint256 c = _attempt.expectedC;
            _attempt.expectedC =
                _seed % 2 == 0 || c == 0 ? c + 1 + (_seed >> 1) % (3 * K) : (_seed >> 1) % c;
            selector = IEtnaInbox.CheckpointMismatch.selector;
        } else if (defect == NONCE_MISMATCH) {
            _attempt.expectedNonce = ghostRecoveryNonce + 1;
            selector = IEtnaInbox.RecoveryNonceMismatch.selector;
        } else if (defect == AUTHORIZATION_EXPIRED) {
            _attempt.validUntil = block.timestamp - 1;
            selector = IEtnaInbox.AuthorizationExpired.selector;
        } else if (defect == FI_UNSORTED) {
            if (ghostTail == ghostHead) return false;
            _unsortIndices(_attempt, _seed);
            selector = IEtnaInbox.FiToClearNotSorted.selector;
        } else {
            // FI_OUT_OF_RANGE
            _attempt.fiToClear = _seed % 2 == 0 && ghostHead != 0
                ? _prepend(_attempt.fiToClear, (_seed >> 1) % ghostHead)
                : _append(_attempt.fiToClear, ghostTail + (_seed >> 1) % 3);
            selector = IEtnaInbox.FiIndexOutOfRange.selector;
        }
        _attempt.expectedError = abi.encodeWithSelector(selector);
        return true;
    }

    function _unsortIndices(RecoveryAttempt memory _attempt, uint256 _seed) internal view {
        uint256[] memory list = _attempt.fiToClear;
        if (list.length >= 2) {
            (list[0], list[1]) = (list[1], list[0]);
            return;
        }
        uint256 index = ghostHead + _seed % (ghostTail - ghostHead);
        _attempt.fiToClear = new uint256[](2);
        (_attempt.fiToClear[0], _attempt.fiToClear[1]) = (index, index);
    }

    function _recordRecovery(RecoveryAttempt memory _attempt) internal {
        uint48 generation = ghostGeneration + 1;
        _origins[generation] = IEtnaInbox.Origin({
            startHeight: _attempt.expectedC,
            l1BlockNumber: block.number,
            l1Timestamp: block.timestamp,
            fallbackKeysHash: ghostFallbackKeysHash,
            forcedInclusionConfig: _forcedInclusionConfig
        });
        ghostGeneration = generation;
        ++ghostRecoveryNonce;
        for (uint256 i; i < _attempt.fiToClear.length; ++i) {
            _saved[_attempt.fiToClear[i]].blanked = true;
        }
        ++recoveries;
        blanked += _attempt.fiToClear.length;
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _storeGhostFallbackKeys(IEtnaInbox.FallbackKey[] memory _keys) internal {
        delete _fallbackKeys;
        for (uint256 i; i < _keys.length; ++i) {
            _fallbackKeys.push(_keys[i]);
        }
        ghostFallbackKeysHash = keccak256(abi.encode(FALLBACK_KEYS_TAG, _keys));
    }

    function _checkRevert(
        Property _property,
        bytes memory _expected,
        bytes memory _reason,
        string memory _call
    )
        internal
    {
        if (_expected.length == 0) {
            _violate(
                _property,
                string.concat(
                    _call, " reverted where the model expects success: ", vm.toString(_reason)
                )
            );
        } else if (keccak256(_reason) != keccak256(_expected)) {
            _violate(
                _property,
                string.concat(
                    _call,
                    " reverted with ",
                    vm.toString(_reason),
                    " instead of ",
                    vm.toString(_expected)
                )
            );
        }
    }

    function _violate(Property _property, string memory _reason) internal {
        if (violations[_property]++ != 0) return;
        string[6] memory names =
            ["checkpoint", "records", "generations", "fees", "queue", "fallback keys"];
        firstViolation[_property] = string.concat(names[uint8(_property)], ": ", _reason);
    }

    function _rand(uint256 _seed, string memory _tag) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(_seed, _tag)));
    }

    function _rand(uint256 _seed, uint256 _index) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(_seed, "burst save", _index)));
    }

    function _min(uint256 _a, uint256 _b) internal pure returns (uint256) {
        return _a < _b ? _a : _b;
    }

    function _append(
        uint256[] memory _list,
        uint256 _value
    )
        internal
        pure
        returns (uint256[] memory list_)
    {
        list_ = new uint256[](_list.length + 1);
        for (uint256 i; i < _list.length; ++i) {
            list_[i] = _list[i];
        }
        list_[_list.length] = _value;
    }

    function _prepend(
        uint256[] memory _list,
        uint256 _value
    )
        internal
        pure
        returns (uint256[] memory list_)
    {
        list_ = new uint256[](_list.length + 1);
        list_[0] = _value;
        for (uint256 i; i < _list.length; ++i) {
            list_[i + 1] = _list[i];
        }
    }
}
