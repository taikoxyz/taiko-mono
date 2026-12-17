// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEtnaInbox } from "../iface/IEtnaInbox.sol";
import { IUnzenProposeCutoff } from "../iface/IUnzenProposeCutoff.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";

import "./EtnaInbox_Layout.sol"; // DO NOT DELETE

/// @title EtnaInbox
/// @notice The L1 Inbox of an Etna PoS chain; see `IEtnaInbox`.
/// @custom:security-contact security@taiko.xyz
// solhint-disable-next-line max-states-count
contract EtnaInbox is IEtnaInbox, EssentialContract {
    // ---------------------------------------------------------------
    // Structs
    // ---------------------------------------------------------------

    /// @dev The landing statement words, in the order they are hashed.
    struct LandStatement {
        bytes32 tag;
        uint256 l1ChainId;
        uint256 l2ChainId;
        address inbox;
        uint256 generation;
        uint256 parentHeight;
        bytes32 parentHash;
        bytes32 parentCometHash;
        bytes32 configHash;
        uint256 lastHeight;
        bytes32 lastBlockHash;
        bytes32 lastCometHash;
        bytes32 lastStateRoot;
        uint256 l1ReferenceBlockNumber;
        bytes32 l1ReferenceBlockHash;
        bytes32 blobHashesHash;
        bytes32 cutHash;
    }

    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------

    /// @notice The landing statement version emitted by `Landed`.
    uint8 public constant VERSION = 1;

    /// @notice The maximum number of blobs of a landing.
    uint256 public constant MAX_BLOBS = 6;

    /// @notice The slot 258 value once initialized.
    uint8 public constant INITIALIZED_STATUS = 3;

    /// @dev The domain tag of the config hash.
    bytes32 private constant _CONFIG_TAG = bytes32("ETNA_CONFIG_V1");

    /// @dev The domain tag of the fallback key hash.
    bytes32 private constant _FALLBACK_KEYS_TAG = bytes32("ETNA_FALLBACK_KEYS_V1");

    /// @dev The maximum number of fallback keys.
    uint256 private constant _MAX_FALLBACK_KEYS = 128;

    /// @dev The minimum `maxAnchorAge` in seconds.
    uint256 private constant _MIN_MAX_ANCHOR_AGE = 1152;

    /// @dev The maximum `U`.
    uint256 private constant _MAX_UNSETTLED_LIMIT = 262_144;

    /// @dev The maximum `maxBatchBlocks`: the largest B whose landing calldata (4 KiB proof plus
    /// B - 1 leaves) fits the EIP-7825 2^24 gas cap at the EIP-7623 floor of 40 gas per byte.
    uint256 private constant _MAX_BATCH_BLOCKS_LIMIT = 12_953;

    /// @dev The domain tag of the landing statement.
    bytes32 private constant _LAND_STATEMENT_TAG = bytes32("TAIKO_ETNA_LAND_V1");

    /// @dev The domain tag of `cutHash`.
    bytes32 private constant _LAND_CUTS_TAG = bytes32("ETNA_LAND_CUTS_V1");

    uint256 private constant _HEIGHT_LIMIT = 2 ** 48;

    uint256 private constant _BLOCKHASH_WINDOW = 256;

    /// @dev The EIP-2935 history storage contract.
    address private constant _HISTORY_STORAGE_ADDRESS = 0x0000F90827F1C53a10cb7A02335B175320002935;

    uint256 private constant _HISTORY_SERVE_WINDOW = 8191;

    // ---------------------------------------------------------------
    // Immutable Variables
    // ---------------------------------------------------------------

    IProofVerifier internal immutable _proofVerifier;

    ISignalService internal immutable _signalService;

    /// @inheritdoc IEtnaInbox
    address public immutable override etnaStaking;

    /// @inheritdoc IEtnaInbox
    uint64 public immutable override l2ChainId;

    /// @inheritdoc IEtnaInbox
    uint64 public immutable override maxBatchBlocks;

    /// @inheritdoc IEtnaInbox
    address public immutable override unzenInbox;

    /// @inheritdoc IEtnaInbox
    uint48 public immutable override etnaForkTime;

    /// @inheritdoc IEtnaInbox
    address public immutable override genesisSetter;

    /// @inheritdoc IEtnaInbox
    uint64 public immutable override unsettledLimit;

    // ---------------------------------------------------------------
    // State Variables
    // ---------------------------------------------------------------

    /// @dev Slots 251-257: reserved.
    uint256[7] private __reserved251;

    /// @dev Slot 258.
    uint8 private _initStatus;

    /// @dev Slots 259-267: reserved.
    uint256[9] private __reserved259;

    /// @dev Slot 268.
    uint48 private _recoveryGeneration;

    /// @dev Slot 269.
    bytes32 private _configHash;

    /// @dev Slots 270-271.
    LandedCheckpoint private _lastCheckpoint;

    /// @dev Slots 272-274.
    GenesisRecord private _genesis;

    /// @dev Slot 275.
    FallbackKey[] private _fallbackKeys;

    /// @dev Slots 276-277: unused.
    uint256[2] private __reserved276;

    /// @dev Slot 278.
    bytes32 private _fallbackKeysHash;

    /// @dev Slot 279.
    uint256 private _minTotalStake;

    /// @dev Slots 280-281: reserved.
    uint256[2] private __reserved280;

    /// @dev Slot 282.
    uint48 private _maxAnchorAge;

    /// @dev Slots 283-284: reserved.
    uint256[2] private __reserved283;

    /// @dev Slot 285.
    mapping(uint256 height => Landing landing) private _landings;

    /// @dev Slots 286-289: reserved.
    uint256[4] private __reserved286;

    /// @dev Slot 290.
    mapping(uint256 generation => Generation record) private _generations;

    /// @dev Slot 291: reserved.
    uint256 private __reserved291;

    /// @dev Slot 292.
    uint256 private _recoveryNonce;

    /// @dev Slot 293.
    RulesSchedule private _rulesSchedule;

    uint256[7] private __gap;

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @notice Sets the implementation's immutable parameters.
    /// @param _config The configuration.
    constructor(Config memory _config) {
        bool switching = _config.unzenInbox != address(0);
        require(
            (_config.etnaForkTime != 0) == switching
                && (_config.genesisSetter != address(0)) == switching
                && (!switching || _config.unzenInbox.code.length != 0),
            InvalidSwitchConfig()
        );
        require(
            _config.unsettledLimit != 0 && _config.unsettledLimit <= _MAX_UNSETTLED_LIMIT,
            InvalidUnsettledLimit()
        );
        require(_config.proofVerifier != address(0), ZERO_ADDRESS());
        require(_config.signalService != address(0), ZERO_ADDRESS());
        require(_config.etnaStaking != address(0), ZERO_ADDRESS());
        require(_config.l2ChainId != 0, ZERO_VALUE());
        require(
            _config.maxBatchBlocks != 0 && _config.maxBatchBlocks <= _MAX_BATCH_BLOCKS_LIMIT,
            InvalidMaxBatchBlocks()
        );

        _proofVerifier = IProofVerifier(_config.proofVerifier);
        _signalService = ISignalService(_config.signalService);
        etnaStaking = _config.etnaStaking;
        l2ChainId = _config.l2ChainId;
        maxBatchBlocks = _config.maxBatchBlocks;
        unzenInbox = _config.unzenInbox;
        etnaForkTime = _config.etnaForkTime;
        genesisSetter = _config.genesisSetter;
        unsettledLimit = _config.unsettledLimit;
    }

    // ---------------------------------------------------------------
    // External Functions
    // ---------------------------------------------------------------

    /// @inheritdoc IEtnaInbox
    function init(InitParams calldata _params) external reinitializer(2) onlyOwner {
        _validateInitParams(_params);
        _checkFallbackKeys(_params.fallbackKeys);

        bytes32 hash = keccak256(
            abi.encode(_CONFIG_TAG, uint256(l2ChainId), etnaStaking, uint256(unsettledLimit))
        );

        _initStatus = INITIALIZED_STATUS;
        _configHash = hash;
        _maxAnchorAge = uint48(_params.maxAnchorAge);
        _storeFallbackKeys(_params.fallbackKeys);
        _minTotalStake = _params.minTotalStake;
        emit MinTotalStakeUpdated(_params.minTotalStake);

        emit EtnaInitialized(hash, etnaStaking, unsettledLimit);

        if (unzenInbox == address(0)) {
            _writeStart(0, _params.genesisBlockHash, _params.genesisStateRoot);
            _signalService.saveCheckpoint(
                ICheckpointStore.Checkpoint({
                    blockNumber: 0,
                    blockHash: _params.genesisBlockHash,
                    stateRoot: _params.genesisStateRoot
                })
            );
        }
    }

    /// @inheritdoc IEtnaInbox
    function setEtnaGenesis(uint48 _s) external nonReentrant {
        require(msg.sender == genesisSetter, NotGenesisSetter());
        require(_initStatus == INITIALIZED_STATUS, NotInitialized());
        require(_genesis.startBlockHash == 0, StartAlreadyWritten());
        require(unzenInbox != address(0) && etnaForkTime != 0, NotSwitching());
        require(_s != 0, InvalidStart());
        require(block.timestamp >= etnaForkTime, BeforeEtnaForkTime());

        uint48 cutoff = IUnzenProposeCutoff(unzenInbox).proposeCutoff();
        require(cutoff != 0 && block.timestamp >= cutoff, ProposalsNotClosed());

        IInbox.CoreState memory unzen = IInbox(unzenInbox).getCoreState();
        require(
            uint256(unzen.nextProposalId) == uint256(unzen.lastFinalizedProposalId) + 1,
            UnzenNotFinalized()
        );
        ICheckpointStore.Checkpoint memory checkpoint = _signalService.getCheckpoint(_s);
        require(unzen.lastFinalizedBlockHash != 0, UnzenTipHashZero());
        require(checkpoint.stateRoot != 0, InvalidStart());
        require(
            block.number <= type(uint48).max && block.timestamp <= type(uint48).max, ValueOverflow()
        );
        _writeStart(_s, unzen.lastFinalizedBlockHash, checkpoint.stateRoot);
    }

    /// @notice Forwards the Unzen Inbox's checkpoints to the SignalService.
    /// @param _checkpoint The checkpoint the Unzen Inbox's `prove` saves.
    function saveCheckpoint(ICheckpointStore.Checkpoint calldata _checkpoint)
        external
        onlyFrom(unzenInbox)
    {
        require(_genesis.startBlockHash == 0, ForwardingClosed());
        _signalService.saveCheckpoint(_checkpoint);
    }

    /// @inheritdoc IEtnaInbox
    function land(
        LandInput calldata _input,
        bytes32[] calldata _leaves,
        bytes calldata _proof
    )
        external
        nonReentrant
    {
        uint48 generation = _recoveryGeneration;
        uint256 c = _lastCheckpoint.height;

        Landing memory parent = _checkRangeAndParent(_input, c, generation);
        _checkLeaves(_input, _leaves, c);

        bytes32 cutHash = keccak256(
            abi.encode(
                _LAND_CUTS_TAG,
                uint256(generation),
                _input.parentHeight,
                _input.lastHeight,
                keccak256(abi.encodePacked(_leaves))
            )
        );
        _proofVerifier.verifyProof(
            0, _hashLandStatement(_input, parent, generation, cutHash), _proof
        );

        _settle(_input, c, generation, cutHash);
    }

    /// @inheritdoc IEtnaInbox
    function recover(
        uint48 _expectedGeneration,
        uint256 _expectedC,
        uint256 _expectedRecoveryNonce,
        uint256 _validUntil,
        uint48 _rules
    )
        external
        onlyOwner
        nonReentrant
    {
        (uint48 c, uint48 newGeneration) = _checkRecoveryState(
            _expectedGeneration, _expectedC, _expectedRecoveryNonce, _validUntil
        );
        RulesSchedule memory schedule = _recoveredRulesSchedule(_rules);
        uint256 nextNonce = _expectedRecoveryNonce + 1;

        bytes32 keysHash = _fallbackKeysHash;
        _recoveryGeneration = newGeneration;
        _recoveryNonce = nextNonce;
        _generations[newGeneration] = Generation({
            startHeight: c,
            l1BlockNumber: block.number,
            l1Timestamp: block.timestamp,
            fallbackKeysHash: keysHash,
            maxAnchorAge: _maxAnchorAge
        });

        emit Recovered(newGeneration, c, block.number, block.timestamp, keysHash);
        _setRulesSchedule(schedule);
    }

    /// @inheritdoc IEtnaInbox
    function scheduleRules(
        uint48 _expectedGeneration,
        uint48 _rules,
        uint48 _time
    )
        external
        onlyOwner
        nonReentrant
    {
        _checkScheduleCall(_expectedGeneration);
        RulesSchedule memory schedule = _rulesSchedule;
        uint256 earliest = block.timestamp + _scheduleMaxAnchorAge();

        if (block.timestamp >= schedule.rulesTime) {
            schedule.activeRules = schedule.nextRules;
        } else {
            require(earliest < schedule.rulesTime, RulesLocked());
        }
        require(
            _rules == schedule.nextRules || uint256(_rules) == uint256(schedule.nextRules) + 1,
            InvalidRules()
        );
        require(_time >= earliest, InvalidScheduleTime());

        schedule.nextRules = _rules;
        schedule.rulesTime = _time;
        _setRulesSchedule(schedule);
    }

    /// @inheritdoc IEtnaInbox
    function scheduleStop(
        uint48 _expectedGeneration,
        uint48 _time
    )
        external
        onlyOwner
        nonReentrant
    {
        _checkScheduleCall(_expectedGeneration);
        RulesSchedule memory schedule = _rulesSchedule;
        uint256 earliest = block.timestamp + _scheduleMaxAnchorAge();

        if (schedule.stopTime != 0) require(earliest < schedule.stopTime, StopLocked());
        if (_time != 0) require(_time >= earliest, InvalidStop());

        schedule.stopTime = _time;
        _setRulesSchedule(schedule);
    }

    /// @inheritdoc IEtnaInbox
    function setFallbackKeys(FallbackKey[] calldata _keys) external onlyOwner nonReentrant {
        require(_initStatus == INITIALIZED_STATUS, NotInitialized());
        _checkFallbackKeys(_keys);
        _storeFallbackKeys(_keys);
    }

    /// @inheritdoc IEtnaInbox
    function setMinTotalStake(uint256 _value) external onlyOwner nonReentrant {
        require(_initStatus == INITIALIZED_STATUS, NotInitialized());
        _minTotalStake = _value;
        emit MinTotalStakeUpdated(_value);
    }

    /// @inheritdoc IEtnaInbox
    function invalidateRecoveryNonce(uint256 _expectedRecoveryNonce)
        external
        onlyOwner
        nonReentrant
    {
        require(_initStatus == INITIALIZED_STATUS, NotInitialized());
        require(_expectedRecoveryNonce == _recoveryNonce, RecoveryNonceMismatch());
        uint256 nextNonce = _recoveryNonce + 1;
        _recoveryNonce = nextNonce;
        emit RecoveryNonceInvalidated(_expectedRecoveryNonce, nextNonce);
    }

    /// @inheritdoc IEtnaInbox
    function recoveryNonce() external view returns (uint256 nonce_) {
        return _recoveryNonce;
    }

    /// @inheritdoc IEtnaInbox
    function isInitialized() external view returns (bool) {
        return _initStatus == INITIALIZED_STATUS;
    }

    /// @inheritdoc IEtnaInbox
    function recoveryGeneration() external view returns (uint48) {
        return _recoveryGeneration;
    }

    /// @inheritdoc IEtnaInbox
    function configHash() external view returns (bytes32) {
        return _configHash;
    }

    /// @inheritdoc IEtnaInbox
    function lastCheckpoint() external view returns (LandedCheckpoint memory) {
        return _lastCheckpoint;
    }

    /// @inheritdoc IEtnaInbox
    function genesis() external view returns (GenesisRecord memory) {
        return _genesis;
    }

    /// @inheritdoc IEtnaInbox
    function etnaStart() external view returns (uint48 height_, bytes32 blockHash_) {
        return (_genesis.genesisHeight, _genesis.startBlockHash);
    }

    /// @inheritdoc IEtnaInbox
    function rulesSchedule() external view returns (RulesSchedule memory) {
        return _rulesSchedule;
    }

    /// @inheritdoc IEtnaInbox
    function getFallbackKeys() external view returns (FallbackKey[] memory) {
        return _fallbackKeys;
    }

    /// @inheritdoc IEtnaInbox
    function fallbackKeysHash() external view returns (bytes32) {
        return _fallbackKeysHash;
    }

    /// @inheritdoc IEtnaInbox
    function minTotalStake() external view returns (uint256) {
        return _minTotalStake;
    }

    /// @inheritdoc IEtnaInbox
    function maxAnchorAge() external view returns (uint48) {
        return _maxAnchorAge;
    }

    /// @inheritdoc IEtnaInbox
    function landings(uint256 _height) external view returns (Landing memory) {
        return _landings[_height];
    }

    /// @inheritdoc IEtnaInbox
    function generations(uint256 _generation) external view returns (Generation memory) {
        return _generations[_generation];
    }

    /// @inheritdoc IEtnaInbox
    function generationStartHeight() external view returns (uint256) {
        require(_genesis.startBlockHash != 0, StartNotWritten());
        return _generations[_recoveryGeneration].startHeight;
    }

    /// @inheritdoc IEtnaInbox
    function signalService() external view returns (address) {
        return address(_signalService);
    }

    /// @inheritdoc IEtnaInbox
    function proofVerifier() external view returns (address) {
        return address(_proofVerifier);
    }

    // ---------------------------------------------------------------
    // Public Functions
    // ---------------------------------------------------------------

    /// @notice Upgrades the implementation and calls `_data` on it, without accepting ETH.
    /// @param _newImplementation The new implementation.
    /// @param _data The call to delegate to the new implementation.
    function upgradeToAndCall(
        address _newImplementation,
        bytes memory _data
    )
        public
        payable
        override
    {
        require(msg.value == 0, EtherNotAccepted());
        super.upgradeToAndCall(_newImplementation, _data);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Checks `(p, h]` against `c`, the generation's start and `maxBatchBlocks`, and that p
    /// has a landing record this generation may build on.
    /// @param _input The landing inputs.
    /// @param _c The checkpoint height.
    /// @param _generation The recovery generation.
    /// @return parent_ The landing record at p.
    function _checkRangeAndParent(
        LandInput calldata _input,
        uint256 _c,
        uint48 _generation
    )
        private
        view
        returns (Landing memory parent_)
    {
        uint256 p = _input.parentHeight;
        uint256 h = _input.lastHeight;
        uint256 startHeight = _generations[_generation].startHeight;

        require(_c < h, AlreadySettled());
        require(startHeight <= p && p <= _c && h < _HEIGHT_LIMIT, InvalidRange());
        require(h - p <= maxBatchBlocks, BatchTooLarge());

        parent_ = _landings[p];
        require(parent_.elHash != 0, MissingParentLanding());
        require(parent_.generation == _generation || p == startHeight, ForeignGeneration());
    }

    /// @dev Checks the leaf count and, when `c` lies inside `(p, h)`, the leaf at `c` against
    /// its landing record.
    /// @param _input The landing inputs.
    /// @param _leaves The cut leaves of the heights p + 1, ..., h - 1.
    /// @param _c The checkpoint height.
    function _checkLeaves(
        LandInput calldata _input,
        bytes32[] calldata _leaves,
        uint256 _c
    )
        private
        view
    {
        uint256 p = _input.parentHeight;
        uint256 h = _input.lastHeight;
        require(_leaves.length == h - p - 1, LeafCountMismatch());

        if (_c > p) {
            Landing storage cur = _landings[_c];
            require(
                _leaves[_c - p - 1] == keccak256(abi.encode(_c, cur.elHash, cur.cometHash)),
                FrontierLeafMismatch()
            );
        }
    }

    /// @param _height The Etna start S.
    /// @param _blockHash The EL block hash of S.
    /// @param _stateRoot The state root of S.
    function _writeStart(uint256 _height, bytes32 _blockHash, bytes32 _stateRoot) private {
        uint48 s = uint48(_height);
        _genesis = GenesisRecord({
            genesisHeight: s,
            l1Block: uint48(block.number),
            startBlockHash: _blockHash,
            startStateRoot: _stateRoot
        });
        _generations[0] = Generation({
            startHeight: _height,
            l1BlockNumber: block.number,
            l1Timestamp: block.timestamp,
            fallbackKeysHash: _fallbackKeysHash,
            maxAnchorAge: _maxAnchorAge
        });
        _lastCheckpoint = LandedCheckpoint({ height: s, blockHash: _blockHash });
        _landings[_height] =
            Landing({ parentHeight: s, generation: 0, elHash: _blockHash, cometHash: 0 });
        emit StartWritten(_height, _blockHash, _stateRoot);
    }

    /// @dev Checks the recovery authorization against the current state.
    /// @param _expectedGeneration The authorized generation.
    /// @param _expectedC The authorized checkpoint height.
    /// @param _expectedRecoveryNonce The authorized nonce.
    /// @param _validUntil The inclusive authorization deadline.
    /// @return c_ The checkpoint height.
    /// @return newGeneration_ The generation recovery starts.
    function _checkRecoveryState(
        uint48 _expectedGeneration,
        uint256 _expectedC,
        uint256 _expectedRecoveryNonce,
        uint256 _validUntil
    )
        private
        view
        returns (uint48 c_, uint48 newGeneration_)
    {
        require(_initStatus == INITIALIZED_STATUS, NotInitialized());
        require(_genesis.startBlockHash != 0, StartNotWritten());
        uint48 generation = _recoveryGeneration;
        require(_expectedGeneration == generation, GenerationMismatch());
        c_ = _lastCheckpoint.height;
        require(_expectedC == c_, CheckpointMismatch());
        require(_expectedRecoveryNonce == _recoveryNonce, RecoveryNonceMismatch());
        require(block.timestamp <= _validUntil, AuthorizationExpired());
        require(generation < type(uint48).max, ValueOverflow());
        newGeneration_ = generation + 1;
        // A generation record is written once.
        require(_generations[newGeneration_].l1BlockNumber == 0, GenerationAlreadyWritten());
        require(
            block.number <= type(uint48).max && block.timestamp <= type(uint48).max, ValueOverflow()
        );
    }

    /// @dev Returns the schedule recovery writes: no stop, and a nonzero `_rules` active at once.
    /// @param _rules Zero, or the new generation's ruleset.
    /// @return schedule_ The new rules schedule.
    function _recoveredRulesSchedule(uint48 _rules)
        private
        view
        returns (RulesSchedule memory schedule_)
    {
        schedule_ = _rulesSchedule;
        if (_rules != 0) {
            require(uint256(_rules) == uint256(schedule_.nextRules) + 1, InvalidRules());
            schedule_.activeRules = _rules;
            schedule_.nextRules = _rules;
            schedule_.rulesTime = 0;
        }
        schedule_.stopTime = 0;
    }

    /// @param _schedule The new rules schedule.
    function _setRulesSchedule(RulesSchedule memory _schedule) private {
        _rulesSchedule = _schedule;
        emit RulesScheduleUpdated(uint256(_schedule.activeRules) | uint256(_schedule.nextRules)
                << 48 | uint256(_schedule.rulesTime) << 96 | uint256(_schedule.stopTime) << 144);
    }

    /// @dev Builds the landing statement the proof must verify, and returns its hash.
    /// @param _input The landing inputs.
    /// @param _parent The landing record at p.
    /// @param _generation The recovery generation.
    /// @param _cutHash The cut hash.
    /// @return The statement hash.
    function _hashLandStatement(
        LandInput calldata _input,
        Landing memory _parent,
        uint48 _generation,
        bytes32 _cutHash
    )
        private
        view
        returns (bytes32)
    {
        LandStatement memory statement;
        statement.tag = _LAND_STATEMENT_TAG;
        statement.l1ChainId = block.chainid;
        statement.l2ChainId = l2ChainId;
        statement.inbox = address(this);
        statement.generation = _generation;
        statement.parentHeight = _input.parentHeight;
        statement.parentHash = _parent.elHash;
        statement.parentCometHash = _parent.cometHash;
        statement.configHash = _configHash;
        statement.lastHeight = _input.lastHeight;
        statement.lastBlockHash = _input.lastBlockHash;
        statement.lastCometHash = _input.lastCometHash;
        statement.lastStateRoot = _input.lastStateRoot;
        statement.l1ReferenceBlockNumber = _input.l1ReferenceBlockNumber;
        statement.l1ReferenceBlockHash = _readL1ReferenceBlockHash(_input.l1ReferenceBlockNumber);
        statement.blobHashesHash = _hashBlobHashes();
        statement.cutHash = _cutHash;
        return keccak256(abi.encode(statement));
    }

    /// @dev Records h as the new checkpoint and saves it to the SignalService.
    /// @param _input The landing inputs.
    /// @param _c The checkpoint height the landing settles on.
    /// @param _generation The recovery generation.
    /// @param _cutHash The cut hash.
    function _settle(
        LandInput calldata _input,
        uint256 _c,
        uint48 _generation,
        bytes32 _cutHash
    )
        private
    {
        uint48 h = uint48(_input.lastHeight);
        bytes32 lastBlockHash = _input.lastBlockHash;

        _lastCheckpoint = LandedCheckpoint({ height: h, blockHash: lastBlockHash });
        _landings[h] = Landing({
            parentHeight: uint48(_c),
            generation: _generation,
            elHash: lastBlockHash,
            cometHash: _input.lastCometHash
        });

        _signalService.saveCheckpoint(
            ICheckpointStore.Checkpoint({
                blockNumber: h, blockHash: lastBlockHash, stateRoot: _input.lastStateRoot
            })
        );

        emit Landed(_input.parentHeight, _c, h, _cutHash, VERSION);
    }

    /// @dev Returns the hash of a past L1 block via `blockhash` or EIP-2935.
    /// @param _number The L1 block number.
    /// @return hash_ The block hash; never zero.
    function _readL1ReferenceBlockHash(uint256 _number) private view returns (bytes32 hash_) {
        require(_number < block.number, ReferenceBlockUnavailable());
        uint256 age = block.number - _number;
        if (age <= _BLOCKHASH_WINDOW) {
            hash_ = blockhash(_number);
        } else {
            require(age <= _HISTORY_SERVE_WINDOW, ReferenceBlockUnavailable());
            (bool success, bytes memory data) =
                _HISTORY_STORAGE_ADDRESS.staticcall(abi.encode(_number));
            require(success && data.length == 32, ReferenceBlockUnavailable());
            hash_ = abi.decode(data, (bytes32));
        }
        require(hash_ != 0, ReferenceBlockUnavailable());
    }

    /// @return The hash of the transaction's blob hash list.
    function _hashBlobHashes() private view returns (bytes32) {
        uint256 count;
        while (count <= MAX_BLOBS && blobhash(count) != 0) {
            ++count;
        }
        require(count != 0 && count <= MAX_BLOBS, InvalidBlobCount());

        bytes32[] memory hashes = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            hashes[i] = blobhash(i);
        }
        return keccak256(abi.encodePacked(hashes));
    }

    /// @dev Checks the genesis hashes against the network kind and the `maxAnchorAge` bounds.
    /// @param _params The initialization inputs.
    function _validateInitParams(InitParams calldata _params) private view {
        bool newNetwork = unzenInbox == address(0);
        require(
            (_params.genesisBlockHash != 0) == newNetwork
                && (_params.genesisStateRoot != 0) == newNetwork,
            InvalidGenesis()
        );
        require(
            _params.maxAnchorAge >= _MIN_MAX_ANCHOR_AGE && _params.maxAnchorAge <= type(uint48).max,
            InvalidMaxAnchorAge()
        );
        require(
            block.number <= type(uint48).max && block.timestamp <= type(uint48).max, ValueOverflow()
        );
    }

    /// @dev Checks 1 to 128 valid keys in strictly ascending order.
    /// @param _keys The fallback key list.
    function _checkFallbackKeys(FallbackKey[] calldata _keys) private view {
        uint256 count = _keys.length;
        require(count != 0 && count <= _MAX_FALLBACK_KEYS, InvalidFallbackKeys());
        for (uint256 i; i < count; ++i) {
            FallbackKey calldata key = _keys[i];
            LibEtnaKeys.decompress(key.ckPrefix, key.ckX);
            if (i == 0) continue;
            FallbackKey calldata previous = _keys[i - 1];
            require(
                key.ckPrefix > previous.ckPrefix
                    || (key.ckPrefix == previous.ckPrefix && key.ckX > previous.ckX),
                InvalidFallbackKeys()
            );
        }
    }

    /// @param _keys The fallback key list.
    function _storeFallbackKeys(FallbackKey[] calldata _keys) private {
        delete _fallbackKeys;
        for (uint256 i; i < _keys.length; ++i) {
            FallbackKey calldata key = _keys[i];
            _fallbackKeys.push(FallbackKey({ ckPrefix: key.ckPrefix, ckX: key.ckX }));
        }
        bytes32 hash = keccak256(abi.encode(_FALLBACK_KEYS_TAG, _keys));
        _fallbackKeysHash = hash;
        emit FallbackKeysUpdated(hash, _keys);
    }

    /// @param _expectedGeneration The recovery generation the call was authorized for.
    function _checkScheduleCall(uint48 _expectedGeneration) private view {
        require(_initStatus == INITIALIZED_STATUS, NotInitialized());
        require(_expectedGeneration == _recoveryGeneration, GenerationMismatch());
    }

    /// @return The maximum anchor age in seconds.
    function _scheduleMaxAnchorAge() private view returns (uint256) {
        if (_genesis.startBlockHash == 0) return _maxAnchorAge;
        return _generations[_recoveryGeneration].maxAnchorAge;
    }
}
