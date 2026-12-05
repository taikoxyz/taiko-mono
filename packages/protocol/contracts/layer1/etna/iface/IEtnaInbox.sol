// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IEtnaInbox
/// @notice The L1 Inbox of an Etna PoS chain: lands proven batches, keeps the forced inclusion
/// queue, the rules schedule and the fallback key set, and runs governance recovery.
/// @dev Section numbers refer to the Etna specification; storage layout is spec appendix B (slots
/// 258-293). Packed words lay fields out in declaration order from the least-significant bit.
/// This file has no imports so clients can copy it as is.
/// @custom:security-contact security@taiko.xyz
interface IEtnaInbox {
    // ---------------------------------------------------------------
    // Structs
    // ---------------------------------------------------------------

    /// @notice The immutable parameters of an Inbox implementation (spec 11).
    struct Config {
        address proofVerifier;
        address signalService;
        /// @notice The `EtnaStaking` proxy on L2; the third word of the config hash.
        address etnaStaking;
        uint64 l2ChainId;
        /// @notice The maximum `h - p` of one landing, in [1, 12,952].
        uint64 maxBatchBlocks;
        /// @notice The forced inclusion fee in Gwei with an empty queue; non-zero.
        uint64 forcedInclusionFeeInGwei;
        /// @notice The number of pending forced inclusions at which the fee doubles; non-zero.
        uint64 forcedInclusionFeeDoubleThreshold;
        address protocolFeeRecipient;
        /// @notice The live Unzen Inbox proxy on a switching network; zero on a new network.
        address unzenInbox;
        /// @notice `ETNA_FORK_TIME` in L1 Unix seconds; zero on a new network.
        uint48 etnaForkTime;
        /// @notice The multisig that alone may call `setOrigin`; zero on a new network. Not part
        /// of the config hash.
        address originMultisig;
        /// @notice `U`, the maximum number of unsettled L2 blocks, in [1, 262,144]; the fourth
        /// word of the config hash.
        uint64 unsettledLimit;
    }

    /// @notice A DAO fallback key (spec 4.3): a SEC1 compressed secp256k1 key `ckPrefix ‖ ckX`.
    struct FallbackKey {
        /// @notice 0x02 for an even Y, 0x03 for an odd Y.
        uint8 ckPrefix;
        /// @notice The X coordinate, big-endian and below the field prime.
        bytes32 ckX;
    }

    /// @notice The inputs of `init` (spec 10 step 5).
    struct InitParams {
        /// @notice Non-zero on a new network; zero on a switching network.
        bytes32 genesisBlockHash;
        /// @notice Non-zero on a new network; zero on a switching network.
        bytes32 genesisStateRoot;
        FallbackKey[] fallbackKeys;
        uint256 minTotalStake;
        /// @notice In seconds, in [1, 2^48).
        uint256 forcedInclusionDelay;
        /// @notice In seconds, in [1152, 2^48).
        uint256 maxAnchorAge;
    }

    /// @notice The public inputs of `land` (spec 6.1).
    struct LandInput {
        /// @notice `p`: the proof origin, a retained checkpoint at or below `c`.
        uint256 parentHeight;
        /// @notice `h`: the terminal height, above `c`.
        uint256 lastHeight;
        bytes32 lastBlockHash;
        /// @notice The CometBFT block hash at `h`.
        bytes32 lastCometHash;
        bytes32 lastStateRoot;
        /// @notice The L1 block whose header chain holds every anchor and proving root used.
        uint256 l1ReferenceBlockNumber;
        /// @notice The forced-inclusion cursor at `h` (the spec's "FI cursor").
        uint256 forcedInclusionHead;
    }

    /// @notice The landed checkpoint `c` (slots 270/271); not the SignalService checkpoint.
    struct LandedCheckpoint {
        uint48 height;
        /// @notice The EL block hash.
        bytes32 blockHash;
    }

    /// @notice The start record (slots 272-274); slot 272 packs the two 48-bit fields.
    /// @dev The start is written exactly when `startBlockHash` is non-zero.
    struct GenesisRecord {
        /// @notice The Etna start S: block 0 on a new network, the last Unzen block otherwise.
        uint48 genesisHeight;
        /// @notice `L1_0`: the L1 block of the start write.
        uint48 l1Block;
        bytes32 startBlockHash;
        bytes32 startStateRoot;
    }

    /// @notice The rules schedule (slot 293, spec 10.1); zero at initialization.
    struct RulesSchedule {
        /// @notice The ruleset of blocks before `rulesTime`.
        uint48 activeRules;
        /// @notice The ruleset of blocks at or after `rulesTime`.
        uint48 nextRules;
        /// @notice An L2 timestamp; 2^48 - 1 cancels `nextRules`.
        uint48 rulesTime;
        /// @notice Zero means no stop.
        uint48 stopTime;
    }

    /// @notice The landing record of a height (slot 285, three words); the first word packs
    /// `parentHeight`, `generation` and `head`. Never pruned.
    struct Landing {
        /// @notice The checkpoint `c` the landing settled on, not the proof origin.
        uint48 parentHeight;
        uint48 generation;
        /// @notice The forced-inclusion cursor at this height.
        uint48 head;
        /// @notice The EL block hash; never zero once written.
        bytes32 elHash;
        /// @notice The CometBFT block hash; zero for the start S.
        bytes32 cometHash;
    }

    /// @notice The forced inclusion delay and maximum anchor age in seconds (slot 282, and the
    /// fifth word of each slot 290 origin record); bits 96 and up are zero.
    struct ForcedInclusionConfig {
        /// @notice Bits 0-47.
        uint48 forcedInclusionDelay;
        /// @notice Bits 48-95.
        uint48 maxAnchorAge;
    }

    /// @notice The per-generation origin record (slot 290, five words; spec 8.4). Written once.
    /// @dev Nodes, guests and the schedule calls take the delay and anchor age from this record,
    /// not from slot 282.
    struct Origin {
        /// @notice The checkpoint height the generation starts from.
        uint256 startHeight;
        /// @notice `R` for a recovery generation, `L1_0` for generation 0.
        uint256 l1BlockNumber;
        uint256 l1Timestamp;
        /// @notice Slot 278 when the record was written.
        bytes32 fallbackKeysHash;
        /// @notice Slot 282 when the record was written.
        ForcedInclusionConfig forcedInclusionConfig;
    }

    /// @notice A forced inclusion queue entry (slot 280, two words); the second word packs
    /// `timestamp` and `l1Block`.
    struct ForcedInclusion {
        /// @notice keccak256 of the submitted bytes; recovery may replace it with keccak256("").
        bytes32 txHash;
        uint48 timestamp;
        uint48 l1Block;
    }

    // ---------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------

    /// @notice Emitted once, when `init` runs.
    /// @param configHash The stored config hash (slot 269).
    /// @param etnaStaking The `EtnaStaking` proxy on L2.
    /// @param unsettledLimit `U`.
    event EtnaInitialized(bytes32 configHash, address etnaStaking, uint256 unsettledLimit);

    /// @notice Emitted once, by the start write (`init` or `setOrigin`).
    /// @param height The Etna start S.
    /// @param blockHash The EL block hash of S.
    /// @param stateRoot The state root of S.
    event StartWritten(uint256 height, bytes32 blockHash, bytes32 stateRoot);

    /// @notice Emitted by `setFallbackKeys` and by `init`.
    /// @param fallbackKeysHash The new fallback key hash (slot 278).
    /// @param keys The stored list.
    event FallbackKeysUpdated(bytes32 indexed fallbackKeysHash, FallbackKey[] keys);

    /// @notice Emitted by `setMinTotalStake` and by `init`.
    /// @param value The new `minTotalStake`.
    event MinTotalStakeUpdated(uint256 value);

    /// @notice Emitted by `scheduleRules`, `scheduleStop` and `recover`.
    /// @param value The new slot 293 word, packed as in `RulesSchedule`.
    event RulesScheduleUpdated(uint256 value);

    /// @notice Emitted when `land` settles `(c, h]` with a proof covering `(p, h]`.
    /// @param parentHeight `p`, the proof origin.
    /// @param checkpointHeight `c`, the checkpoint the landing settled on.
    /// @param lastHeight `h`, the new checkpoint.
    /// @param cutHash The hash over the cut leaves of the heights strictly inside `(p, h)`.
    /// @param version The landing statement version, 1.
    event Landed(
        uint256 indexed parentHeight,
        uint256 indexed checkpointHeight,
        uint256 indexed lastHeight,
        bytes32 cutHash,
        uint8 version
    );

    /// @notice Emitted when a transaction enters the forced inclusion queue.
    /// @param index The assigned queue index.
    /// @param tx The submitted bytes; the entry stores only their hash.
    /// @param feeWei The fee charged in wei, excluding the refunded overpayment.
    event ForcedInclusionSaved(uint48 indexed index, bytes tx, uint256 feeWei);

    /// @notice Emitted when the Inbox's ETH balance is swept to `protocolFeeRecipient`.
    /// @param amount The amount swept in wei.
    event ProtocolFeesSwept(uint256 amount);

    /// @notice Emitted when the owner invalidates unexecuted recovery authorizations.
    /// @param oldNonce The previous nonce.
    /// @param newNonce The new nonce, oldNonce + 1.
    event RecoveryNonceInvalidated(uint256 oldNonce, uint256 newNonce);

    /// @notice Emitted when governance recovery starts a new generation (spec 8).
    /// @dev The record's fifth word is read from `origins(newGeneration)`.
    /// @param newGeneration The new recovery generation.
    /// @param checkpointHeight `c`, the checkpoint the generation starts from.
    /// @param l1BlockNumber The number of the execution block `R`.
    /// @param l1Timestamp The timestamp of `R`.
    /// @param fallbackKeysHash The fallback key hash the new origin record holds.
    /// @param fiToClear The blanked forced inclusion indices, strictly increasing.
    event Recovered(
        uint48 indexed newGeneration,
        uint256 checkpointHeight,
        uint256 l1BlockNumber,
        uint256 l1Timestamp,
        bytes32 fallbackKeysHash,
        uint256[] fiToClear
    );

    // ---------------------------------------------------------------
    // External Functions
    // ---------------------------------------------------------------

    /// @notice Initializes the Inbox (spec 10 step 5).
    /// @dev Only the owner, by upgrading from the bootstrap implementation. On a new network it
    /// also performs the start write with S = 0; on a switching network `setOrigin` does.
    /// @param _params The initialization inputs.
    function init(InitParams calldata _params) external;

    /// @notice Writes the Etna start S on a switching network (spec 10 step 5).
    /// @dev Only `originMultisig()`, which is trusted only to supply S, the Unzen Inbox's
    /// finalized tip height; L1 does not tie S to that tip, nodes and guests reject a mismatch.
    /// Reverts on a new network.
    /// @param _s The Etna start S, the last Unzen block.
    function setOrigin(uint48 _s) external;

    /// @notice Lands a proven batch: settles `(c, h]` with a proof covering `(p, h]` (spec 6.1).
    /// @dev Permissionless; shares `recover`'s reentrancy lock. `c` is read at execution.
    /// @param _input The batch's public inputs.
    /// @param _leaves The cut leaves of the heights p + 1, ..., h - 1, in height order.
    /// @param _proof The two sub-proofs (spec 6.2).
    function land(
        LandInput calldata _input,
        bytes32[] calldata _leaves,
        bytes calldata _proof
    )
        external;

    /// @notice Appends a forced transaction to the queue and charges the current fee (spec 7.1).
    /// @dev At most 8,192 bytes, encoding not checked; overpayment is refunded to the caller.
    /// @param _tx The raw transaction bytes, published in `ForcedInclusionSaved`.
    function saveForcedInclusion(bytes calldata _tx) external payable;

    /// @notice Sends the Inbox's whole ETH balance to `protocolFeeRecipient` (spec 7.1).
    /// @dev Permissionless and unaffected by pause.
    function sweepProtocolFees() external;

    /// @notice Starts a new recovery generation at the current checkpoint `c` (spec 8).
    /// @dev Only the owner; shares `land`'s lock, is atomic and makes no external call.
    /// @param _expectedGeneration The recovery generation the call was authorized for.
    /// @param _expectedC The checkpoint height the call was authorized for.
    /// @param _expectedRecoveryNonce The exact current authorization nonce (slot 292).
    /// @param _validUntil The inclusive L1 Unix timestamp deadline in seconds.
    /// @param _fiToClear The queue indices to blank, strictly increasing.
    /// @param _rules Zero, or the ruleset the new generation runs from its first block.
    function recover(
        uint48 _expectedGeneration,
        uint256 _expectedC,
        uint256 _expectedRecoveryNonce,
        uint256 _validUntil,
        uint256[] calldata _fiToClear,
        uint48 _rules
    )
        external;

    /// @notice Schedules the next ruleset (spec 10.1).
    /// @dev Owner only, under the Inbox lock. An equal `_rules` reschedules the pending ruleset;
    /// `_time` = 2^48 - 1 cancels it.
    /// @param _expectedGeneration The recovery generation the call was authorized for.
    /// @param _rules The ruleset number.
    /// @param _time The L2 timestamp from which it applies.
    function scheduleRules(
        uint48 _expectedGeneration,
        uint48 _rules,
        uint48 _time
    )
        external;

    /// @notice Schedules, moves or cancels the planned stop (spec 10.1).
    /// @dev Owner only, under the Inbox lock.
    /// @param _expectedGeneration The recovery generation the call was authorized for.
    /// @param _time The stop time, or 0 for no stop.
    function scheduleStop(uint48 _expectedGeneration, uint48 _time) external;

    /// @notice Replaces the DAO fallback key set (spec 4.3).
    /// @dev Owner only, under the Inbox lock, unaffected by pause; applies at once. 1 to 128 keys
    /// in strictly ascending order of `ckPrefix ‖ ckX`.
    /// @param _keys The new list.
    function setFallbackKeys(FallbackKey[] calldata _keys) external;

    /// @notice Sets `minTotalStake`, the total stake a staking candidate needs to sign instead of
    /// the fallback key set (spec 4.3).
    /// @dev Owner only, under the Inbox lock, unaffected by pause; applies at once. 2^256 - 1 makes
    /// no staking candidate usable.
    /// @param _value The new threshold in token base units.
    function setMinTotalStake(uint256 _value) external;

    /// @notice Invalidates all unexecuted recovery authorizations carrying the current nonce.
    /// @dev Owner only, under the Inbox lock. Rollback upgrades must preserve and increment the
    /// nonce, never restore an old value (spec 8.3).
    /// @param _expectedRecoveryNonce The nonce to invalidate.
    function invalidateRecoveryNonce(uint256 _expectedRecoveryNonce) external;

    /// @notice Returns the recovery authorization nonce.
    /// @return nonce_ Slot 292, initially zero.
    function recoveryNonce() external view returns (uint256 nonce_);

    /// @notice Returns whether `init` has run.
    /// @return Whether the Inbox is initialized.
    function isInitialized() external view returns (bool);

    /// @notice Returns the recovery generation (slot 268).
    /// @return The recovery generation.
    function recoveryGeneration() external view returns (uint48);

    /// @notice Returns the config hash (slot 269, appendix A).
    /// @return The config hash; zero before initialization.
    function configHash() external view returns (bytes32);

    /// @notice Returns the latest landed checkpoint `c` (slots 270/271).
    /// @return The checkpoint.
    function lastCheckpoint() external view returns (LandedCheckpoint memory);

    /// @notice Returns the start record (slots 272-274).
    /// @return The start record; zero before the start write.
    function genesis() external view returns (GenesisRecord memory);

    /// @notice Returns the Etna start S and its hash.
    /// @return height_ S (slot 272).
    /// @return blockHash_ The EL block hash of S; zero exactly before the start write.
    function etnaStart() external view returns (uint48 height_, bytes32 blockHash_);

    /// @notice Returns the rules schedule (slot 293).
    /// @return The rules schedule.
    function rulesSchedule() external view returns (RulesSchedule memory);

    /// @notice Returns the stored fallback key list (slot 275).
    /// @return The list; empty before initialization.
    function getFallbackKeys() external view returns (FallbackKey[] memory);

    /// @notice Returns the fallback key hash (slot 278).
    /// @return The hash of `getFallbackKeys()`; zero before initialization.
    function fallbackKeysHash() external view returns (bytes32);

    /// @notice Returns `minTotalStake` (slot 279).
    /// @return The threshold in token base units.
    function minTotalStake() external view returns (uint256);

    /// @notice Returns the forced inclusion delay in seconds (slot 282).
    /// @dev The value the next origin record copies; a generation uses its own record's value.
    /// @return The forced inclusion delay; zero before initialization.
    function forcedInclusionDelay() external view returns (uint48);

    /// @notice Returns the maximum anchor age in seconds (slot 282).
    /// @dev The value the next origin record copies; a generation uses its own record's value.
    /// @return The maximum anchor age; zero before initialization.
    function maxAnchorAge() external view returns (uint48);

    /// @notice Returns the landing record of an L2 height (slot 285).
    /// @param _height The L2 height.
    /// @return The record; all zero if no landing ended at `_height`.
    function landings(uint256 _height) external view returns (Landing memory);

    /// @notice Returns the per-generation origin record (slot 290).
    /// @param _generation The recovery generation.
    /// @return The origin; all zero if the generation has not started.
    function origins(uint256 _generation) external view returns (Origin memory);

    /// @notice Returns `origins(recoveryGeneration()).startHeight`.
    /// @dev Reverts with `StartNotWritten` before the start write.
    /// @return The start height.
    function generationStartHeight() external view returns (uint256);

    /// @notice Returns the forced inclusion queue pointers (slot 281).
    /// @return head_ The index of the next entry to consume.
    /// @return tail_ The index of the next submission.
    function getForcedInclusionState() external view returns (uint48 head_, uint48 tail_);

    /// @notice Returns a stored queue entry, consumed or not.
    /// @param _index The queue index.
    /// @return The entry; all zero at or beyond the tail.
    function getForcedInclusion(uint48 _index) external view returns (ForcedInclusion memory);

    /// @notice Returns pending queue entries starting at `_start`.
    /// @dev Empty if `_start` is outside [head, tail).
    /// @param _start The first queue index.
    /// @param _maxCount The maximum number of entries.
    /// @return At most min(_maxCount, tail - _start) entries.
    function getForcedInclusions(
        uint48 _start,
        uint48 _maxCount
    )
        external
        view
        returns (ForcedInclusion[] memory);

    /// @notice Returns the fee in Gwei of the next forced inclusion (spec 7.1).
    /// @dev Capped at type(uint64).max.
    /// @return feeInGwei_ The fee in Gwei.
    function getCurrentForcedInclusionFee() external view returns (uint64 feeInGwei_);

    /// @notice Returns the `EtnaStaking` proxy on L2.
    /// @return The EtnaStaking proxy address.
    function etnaStaking() external view returns (address);

    /// @notice Returns the SignalService that stores the landed checkpoints.
    /// @return The SignalService address.
    function signalService() external view returns (address);

    /// @notice Returns the verifier of `land` proofs.
    /// @return The verifier address.
    function proofVerifier() external view returns (address);

    /// @notice Returns the chain id of the Etna L2.
    /// @return The L2 chain id.
    function l2ChainId() external view returns (uint64);

    /// @notice Returns the maximum `h - p` of one landing.
    /// @return The maximum batch size in L2 blocks.
    function maxBatchBlocks() external view returns (uint64);

    /// @notice Returns the forced inclusion fee in Gwei with an empty queue.
    /// @return The base fee in Gwei.
    function forcedInclusionFeeInGwei() external view returns (uint64);

    /// @notice Returns the number of pending forced inclusions at which the fee doubles.
    /// @return The doubling threshold.
    function forcedInclusionFeeDoubleThreshold() external view returns (uint64);

    /// @notice Returns the DAO treasury that receives the swept forced inclusion fees.
    /// @return The protocol fee recipient.
    function protocolFeeRecipient() external view returns (address);

    /// @notice Returns the live Unzen Inbox; zero on a new network.
    /// @return The Unzen Inbox proxy.
    function unzenInbox() external view returns (address);

    /// @notice Returns `ETNA_FORK_TIME`, the earliest time of `setOrigin`; zero on a new network.
    /// @return The fork time in L1 Unix seconds.
    function etnaForkTime() external view returns (uint48);

    /// @notice Returns the multisig that alone may call `setOrigin`; zero on a new network.
    /// @return The origin multisig.
    function originMultisig() external view returns (address);

    /// @notice Returns `U`, the maximum number of unsettled L2 blocks.
    /// @return The limit, in [1, 262,144].
    function unsettledLimit() external view returns (uint64);

    // ---------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------

    error NotInitialized();
    error StartNotWritten();
    error StartAlreadyWritten();
    error OriginAlreadyWritten();
    error BeforeEtnaForkTime();
    error InvalidStart();
    error NotSwitching();
    error InvalidSwitchConfig();
    error InvalidUnsettledLimit();
    error ProposalsNotClosed();
    error UnzenNotFinalized();
    error NotOriginMultisig();
    error UnzenTipHashZero();
    error ForwardingClosed();
    error InvalidRules();
    error InvalidScheduleTime();
    error RulesLocked();
    error StopLocked();
    error InvalidStop();
    error RecoveryNonceMismatch();
    error AuthorizationExpired();
    error InvalidMaxBatchBlocks();
    error ForcedInclusionFeeZero();
    error ForcedInclusionFeeDoubleThresholdZero();
    error InvalidGenesis();
    error InvalidForcedInclusionDelay();
    error InvalidMaxAnchorAge();
    error ValueOverflow();
    error AlreadySettled();
    error InvalidRange();
    error BatchTooLarge();
    error MissingOrigin();
    error ForeignGeneration();
    error LeafCountMismatch();
    error ForcedInclusionHeadMismatch();
    error FrontierLeafMismatch();
    error InvalidForcedInclusionHead();
    error ReferenceBlockUnavailable();
    error InvalidBlobCount();
    error ForcedTransactionTooLarge();
    error InsufficientFee();
    error GenerationMismatch();
    error CheckpointMismatch();
    error FiToClearNotSorted();
    error FiIndexOutOfRange();
    error EtherNotAccepted();
    error InvalidFallbackKeys();
}
