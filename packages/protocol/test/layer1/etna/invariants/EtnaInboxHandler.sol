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
        FallbackKeys
    }

    struct Deployment {
        EtnaInbox inbox;
        SignalService signalService;
        MockLandProofVerifier verifier;
        address owner;
        uint64 l2ChainId;
        uint64 maxBatchBlocks;
        bytes32 configHash;
        bytes32 genesisBlockHash;
        bytes32 genesisStateRoot;
        IEtnaInbox.FallbackKey[] fallbackKeys;
        uint256 minTotalStake;
        uint48 maxAnchorAge;
        /// @dev The keys `setFallbackKeys` draws from, sorted as the Inbox requires.
        IEtnaInbox.FallbackKey[] keyPool;
    }

    /// @dev The honest chain at a height.
    struct Cut {
        bytes32 elHash;
        bytes32 cometHash;
        bytes32 stateRoot;
    }

    struct LandAttempt {
        uint256 defect;
        uint256 c;
        uint256 startHeight;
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
        bytes expectedError;
    }

    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------

    /// @dev Landing defects.
    uint256 internal constant VALID = 0;
    uint256 internal constant ALREADY_SETTLED = 1;
    uint256 internal constant OUT_OF_RANGE = 2;
    uint256 internal constant TOO_LONG = 3;
    uint256 internal constant MISSING_PARENT_LANDING = 4;
    uint256 internal constant LEAF_COUNT = 5;
    uint256 internal constant FRONTIER_LEAF = 6;
    uint256 internal constant REFERENCE = 7;
    uint256 internal constant BLOB_COUNT = 8;
    uint256 internal constant INTERIOR_LEAF = 9;
    uint256 internal constant FALSE_INPUT = 10;
    uint256 internal constant REJECTED_PROOF = 11;
    uint256 internal constant LAND_MODES = 12;

    /// @dev Recovery defects.
    uint256 internal constant NOT_OWNER = 1;
    uint256 internal constant GENERATION_MISMATCH = 2;
    uint256 internal constant CHECKPOINT_MISMATCH = 3;
    uint256 internal constant NONCE_MISMATCH = 4;
    uint256 internal constant AUTHORIZATION_EXPIRED = 5;
    uint256 internal constant RECOVERY_MODES = 6;

    /// @dev The EIP-2935 history storage contract and its runtime code.
    address internal constant HISTORY_STORAGE = 0x0000F90827F1C53a10cb7A02335B175320002935;
    bytes internal constant HISTORY_STORAGE_CODE = hex"3373fffffffffffffffffffffffffffffffffffffffe"
        hex"14604657602036036042575f35600143038111"
        hex"604257611fff81430311604257611fff9006545f5260205ff35b5f5ffd5b5f35611fff60014303065500";
    uint256 internal constant HISTORY_SERVE_WINDOW = 8191;

    bytes internal constant PROOF = "etna proof";
    uint256 internal constant MAX_BLOBS = 6;
    uint256 internal constant HEIGHT_LIMIT = 2 ** 48;
    bytes32 internal constant FALLBACK_KEYS_TAG = bytes32("ETNA_FALLBACK_KEYS_V1");

    // ---------------------------------------------------------------
    // Configuration
    // ---------------------------------------------------------------

    EtnaInbox public immutable inbox;
    SignalService public immutable signalService;
    MockLandProofVerifier public immutable verifier;
    address public immutable owner;
    uint64 public immutable l2ChainId;
    bytes32 public immutable configHash;
    /// @dev The longest `h - p`.
    uint256 public immutable maxSpan;

    address[] internal _landers;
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
    mapping(uint256 generation => IEtnaInbox.Generation) internal _generations;
    /// @dev Slot 260, which only an Inbox upgrade rewrites.
    uint48 public ghostMaxAnchorAge;

    IEtnaInbox.FallbackKey[] internal _fallbackKeys;
    bytes32 public ghostFallbackKeysHash;
    uint256 public ghostMinTotalStake;

    mapping(Property => uint256) public violations;
    mapping(Property => string) public firstViolation;

    // ---------------------------------------------------------------
    // Statistics
    // ---------------------------------------------------------------

    uint256 public landings;
    uint256 public recoveries;

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @dev Must run in the block of the Inbox's `init`: it is generation 0's L1 start block.
    constructor(Deployment memory _deployment) {
        inbox = _deployment.inbox;
        signalService = _deployment.signalService;
        verifier = _deployment.verifier;
        owner = _deployment.owner;
        l2ChainId = _deployment.l2ChainId;
        configHash = _deployment.configHash;
        maxSpan = _deployment.maxBatchBlocks;

        for (uint256 i; i < 2; ++i) {
            _landers.push(vm.addr(0xe7a1a0 + i));
        }
        for (uint256 i; i < _deployment.keyPool.length; ++i) {
            _keyPool.push(_deployment.keyPool[i]);
        }
        _storeGhostFallbackKeys(_deployment.fallbackKeys);
        ghostMinTotalStake = _deployment.minTotalStake;
        ghostMaxAnchorAge = _deployment.maxAnchorAge;

        _checkpoints.push(0);
        _records[0].elHash = _deployment.genesisBlockHash;
        _cuts[0] = Cut({
            elHash: _deployment.genesisBlockHash,
            cometHash: 0,
            stateRoot: _deployment.genesisStateRoot
        });
        _generations[0] = IEtnaInbox.Generation({
            startHeight: 0,
            l1BlockNumber: block.number,
            l1Timestamp: block.timestamp,
            fallbackKeysHash: ghostFallbackKeysHash,
            maxAnchorAge: ghostMaxAnchorAge
        });
    }

    // ---------------------------------------------------------------
    // Fuzzed actions
    // ---------------------------------------------------------------

    /// @notice Lands the honest chain from a parent of the current generation; about one call
    /// in three is broken in exactly one way instead.
    function land(uint256 _seed) external {
        LandAttempt memory attempt;
        attempt.c = _checkpoints[_checkpoints.length - 1];
        attempt.startHeight = _generations[ghostGeneration].startHeight;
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

    /// @notice Invalidates two in three recoveries so generations can span several checkpoints.
    function recover(uint256 _seed) external {
        RecoveryAttempt memory attempt;
        attempt.caller = owner;
        attempt.expectedGeneration = ghostGeneration;
        attempt.expectedC = _checkpoints[_checkpoints.length - 1];
        attempt.expectedNonce = ghostRecoveryNonce;
        attempt.validUntil = block.timestamp;
        attempt.defect = _rand(_seed, "mode") % 3 != 0
            ? 1 + _rand(_seed, "defect") % (RECOVERY_MODES - 1)
            : VALID;
        _breakRecovery(attempt, _rand(_seed, "break"));

        vm.prank(attempt.caller);
        try inbox.recover(
            attempt.expectedGeneration,
            attempt.expectedC,
            attempt.expectedNonce,
            attempt.validUntil,
            0
        ) {
            if (attempt.expectedError.length != 0) {
                _violate(Property.Generations, "a recovery the model rejects was accepted");
                return;
            }
            _recordRecovery(attempt);
        } catch (bytes memory reason) {
            _checkRevert(Property.Generations, attempt.expectedError, reason, "recover");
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
        } catch (bytes memory reason) {
            _checkRevert(Property.FallbackKeys, "", reason, "setFallbackKeys");
        }
    }

    /// @notice The owner sets `minTotalStake` to any value.
    function setMinTotalStake(uint256 _value) external {
        vm.prank(owner);
        try inbox.setMinTotalStake(_value) {
            ghostMinTotalStake = _value;
        } catch (bytes memory reason) {
            _checkRevert(Property.FallbackKeys, "", reason, "setMinTotalStake");
        }
    }

    /// @notice Models an Inbox upgrade rewriting slot 260 with values `init` would accept.
    function rewriteMaxAnchorAge(uint256 _seed) external {
        ghostMaxAnchorAge = uint48(1152 + _seed % (uint256(type(uint48).max) - 1151));
        vm.store(address(inbox), bytes32(uint256(260)), bytes32(uint256(ghostMaxAnchorAge)));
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

    function generationAt(uint256 _generation)
        external
        view
        returns (IEtnaInbox.Generation memory)
    {
        return _generations[_generation];
    }

    function ghostFallbackKeys() external view returns (IEtnaInbox.FallbackKey[] memory) {
        return _fallbackKeys;
    }

    // ---------------------------------------------------------------
    // Landings
    // ---------------------------------------------------------------

    /// @dev Draws the honest landing.
    function _shapeLanding(LandAttempt memory _attempt, uint256 _seed) internal {
        uint256 c = _attempt.c;
        uint256 p = _pickParent(
            _rand(_seed, "parent"), c, _attempt.startHeight, _attempt.defect == FRONTIER_LEAF
        );
        uint256 h = c + 1 + _rand(_seed, "height") % (p + maxSpan - c);

        _attempt.newCuts = new Cut[](h - c);
        for (uint256 i; i < _attempt.newCuts.length; ++i) {
            _attempt.newCuts[i] = _newCut(c + i + 1);
        }
        _attempt.leaves = new bytes32[](h - p - 1);
        for (uint256 i; i < _attempt.leaves.length; ++i) {
            uint256 x = p + i + 1;
            Cut memory cut = _cutAt(_attempt, x);
            _attempt.leaves[i] = LibEtnaLandStatement.cutLeaf(x, cut.elHash, cut.cometHash);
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
            l1ReferenceBlockNumber: referenceNumber
        });
        _attempt.blobHashes = _blobHashes(1 + _rand(_seed, "blobs") % MAX_BLOBS, _seed);
    }

    /// @dev A parent of the current generation within `maxSpan` of `c + 1`. Every checkpoint at
    /// or above the start height is the generation start or was landed in the current generation.
    function _pickParent(
        uint256 _seed,
        uint256 _c,
        uint256 _startHeight,
        bool _belowC
    )
        internal
        view
        returns (uint256)
    {
        uint256 lowest = _c + 1 > maxSpan ? _c + 1 - maxSpan : 0;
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

    /// @dev Hashes differ per generation.
    function _newCut(uint256 _x) internal view returns (Cut memory) {
        return Cut({
            elHash: keccak256(abi.encode("etna el", ghostGeneration, _x)),
            cometHash: keccak256(abi.encode("etna comet", ghostGeneration, _x)),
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
        Cut memory drawn = _attempt.newCuts[_x - _attempt.c - 1];
        return Cut({ elHash: drawn.elHash, cometHash: drawn.cometHash, stateRoot: drawn.stateRoot });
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
        if (preimage.length != 544) _violate(Property.Checkpoint, "the statement is not 17 words");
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
            input.lastHeight = c - _seed % (c + 1);
            selector = IEtnaInbox.AlreadySettled.selector;
        } else if (defect == OUT_OF_RANGE) {
            _breakRange(_attempt, _seed);
            selector = IEtnaInbox.InvalidRange.selector;
        } else if (defect == TOO_LONG) {
            input.lastHeight = input.parentHeight + maxSpan + 1 + _seed % 3;
            selector = IEtnaInbox.BatchTooLarge.selector;
        } else if (defect == MISSING_PARENT_LANDING) {
            if (!_breakParent(_attempt, _seed)) return false;
            selector = IEtnaInbox.MissingParentLanding.selector;
        } else if (defect == LEAF_COUNT) {
            _breakLeafCount(_attempt, _seed);
            selector = IEtnaInbox.LeafCountMismatch.selector;
        } else if (defect == FRONTIER_LEAF) {
            if (c == input.parentHeight) return false;
            _breakLeaf(_attempt, c - input.parentHeight - 1, _seed);
            selector = IEtnaInbox.FrontierLeafMismatch.selector;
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
            input.lastHeight = HEIGHT_LIMIT + (_seed >> 2) % 3;
        } else {
            input.parentHeight = _attempt.c + 1 + (_seed >> 2) % 3;
        }
    }

    /// @dev Moves p to a reachable current-generation height with no record; false if none.
    function _breakParent(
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
        for (uint256 x = lowest; x <= _attempt.c; ++x) {
            if (_records[x].elHash == 0) ++candidates;
        }
        if (candidates == 0) return false;
        uint256 pick = _seed % candidates;
        for (uint256 x = lowest; x <= _attempt.c; ++x) {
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
        uint256 x = _attempt.input.parentHeight + _index + 1;
        Cut memory cut = _cutAt(_attempt, x);
        uint256 mode = _seed % 3;
        if (mode == 0) x += 1 + (_seed >> 2) % 5;
        else if (mode == 1) cut.elHash = keccak256(abi.encode(cut.elHash));
        else cut.cometHash = keccak256(abi.encode(cut.cometHash));
        _attempt.leaves[_index] = LibEtnaLandStatement.cutLeaf(x, cut.elHash, cut.cometHash);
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
        if (frontier && index == _attempt.c - p - 1) index = (index + 1) % length;
        _breakLeaf(_attempt, index, _seed >> 8);
        return true;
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
    }

    function _recordLanding(LandAttempt memory _attempt) internal {
        IEtnaInbox.LandInput memory input = _attempt.input;
        for (uint256 i; i < _attempt.newCuts.length; ++i) {
            _cuts[_attempt.c + i + 1] = _attempt.newCuts[i];
        }
        _records[input.lastHeight] = IEtnaInbox.Landing({
            parentHeight: uint48(_attempt.c),
            generation: ghostGeneration,
            elHash: input.lastBlockHash,
            cometHash: input.lastCometHash
        });
        _checkpoints.push(input.lastHeight);
        ++landings;
    }

    /// @dev The invariants check every other slot.
    function _checkNothingSaved(LandAttempt memory _attempt) internal {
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

    function _breakRecovery(RecoveryAttempt memory _attempt, uint256 _seed) internal view {
        uint256 defect = _attempt.defect;
        if (defect == VALID) return;
        if (defect == NOT_OWNER) {
            _attempt.caller = _landers[_seed % _landers.length];
            _attempt.expectedError =
                abi.encodeWithSignature("Error(string)", "Ownable: caller is not the owner");
            return;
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
                _seed % 2 == 0 || c == 0 ? c + 1 + (_seed >> 1) % 3 : (_seed >> 1) % c;
            selector = IEtnaInbox.CheckpointMismatch.selector;
        } else if (defect == NONCE_MISMATCH) {
            _attempt.expectedNonce = ghostRecoveryNonce + 1;
            selector = IEtnaInbox.RecoveryNonceMismatch.selector;
        } else {
            _attempt.validUntil = block.timestamp - 1;
            selector = IEtnaInbox.AuthorizationExpired.selector;
        }
        _attempt.expectedError = abi.encodeWithSelector(selector);
    }

    function _recordRecovery(RecoveryAttempt memory _attempt) internal {
        uint48 generation = ghostGeneration + 1;
        _generations[generation] = IEtnaInbox.Generation({
            startHeight: _attempt.expectedC,
            l1BlockNumber: block.number,
            l1Timestamp: block.timestamp,
            fallbackKeysHash: ghostFallbackKeysHash,
            maxAnchorAge: ghostMaxAnchorAge
        });
        ghostGeneration = generation;
        ++ghostRecoveryNonce;
        ++recoveries;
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
        string[4] memory names = ["checkpoint", "records", "generations", "fallback keys"];
        firstViolation[_property] = string.concat(names[uint8(_property)], ": ", _reason);
    }

    function _rand(uint256 _seed, string memory _tag) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(_seed, _tag)));
    }
}
