// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IEtnaStaking
/// @notice The L2 staking contract the Etna candidate validator set comes from (spec 4.1, 4.2).
/// @dev Nodes and guests read the snapshot from ERC-7201 storage `taiko.etna.staking`
/// (appendix B), not through this interface.
/// @custom:security-contact security@taiko.xyz
interface IEtnaStaking {
    // ---------------------------------------------------------------
    // Structs
    // ---------------------------------------------------------------

    /// @notice The immutable parameters of a staking implementation (spec 11).
    struct Config {
        /// @notice The bridged TAIKO token on L2.
        address token;
        uint256 l1ChainId;
        /// @notice The Etna Inbox proxy on L1.
        address inbox;
        /// @notice Token base units per unit of voting power; at least 867,361,738 so total power
        /// stays within CometBFT's limit.
        uint256 vpUnit;
        /// @notice The number of seats, in [1, 128].
        uint256 nMax;
        /// @notice In [1, `missReleaseLimit`].
        uint256 missLimit;
        /// @notice Basis points of effStake, in [1, 10,000].
        uint256 missSlashBps;
        /// @notice In [`missLimit`, 65,535].
        uint256 missReleaseLimit;
        /// @notice In L2 blocks, in [1, 2^48).
        uint256 withdrawalDelay;
        /// @notice Below 10,000; zero allowed.
        uint256 slashBountyBps;
        /// @notice Nonzero and not `token`.
        address slashSink;
        /// @notice In [1, 10,000].
        uint256 forfeitBps;
        /// @notice Manages the consensus-key allowlist through `setKeyAllowed`; zero leaves
        /// seat-taking open to every key.
        address registrar;
    }

    /// @notice A CometBFT vote submitted as double-sign evidence (spec 4.1, appendix A).
    struct Vote {
        /// @notice 1 for prevote, 2 for precommit.
        uint8 voteType;
        /// @notice In [1, 2^63).
        uint64 height;
        /// @notice Below 2^31.
        uint32 round;
        /// @notice The CometBFT block id hash (`cometHash` in `IEtnaInbox`), not an EL hash: empty
        /// or exactly 32 bytes. A nil vote has both hashes empty and partsTotal zero.
        bytes blockHash;
        uint32 partsTotal;
        /// @notice Empty or exactly 32 bytes.
        bytes partsHash;
        /// @notice A signed int64 as its two's-complement pattern; every value is accepted.
        uint64 timestampSeconds;
        /// @notice A signed int32 as its two's-complement pattern; every value is accepted.
        uint32 timestampNanos;
        /// @notice The recovery generation of the chain id the vote is signed under.
        uint48 generation;
        /// @notice 65 bytes R ‖ S ‖ V, with V in {0, 1} and S at most n / 2.
        bytes signature;
    }

    /// @notice An occupied record of the candidate snapshot (appendix A).
    struct SeatMember {
        /// @notice Below 128.
        uint8 seat;
        uint8 ckPrefix;
        bytes32 ckX;
        /// @notice floor(effStake / vpUnit) when the record was written.
        uint64 power;
    }

    /// @notice A bond's record, kept from registration on.
    struct Bond {
        /// @notice Zero once withdrawn.
        address owner;
        uint8 ckPrefix;
        bool withdrawn;
        bool holdsSeat;
        /// @notice Meaningful only while `holdsSeat` is set.
        uint8 seat;
        /// @notice An L2 block; 2^48 - 1 while no exit is set.
        uint48 exitHeight;
        bytes32 ckX;
        /// @notice In token base units; zero once slashed or withdrawn.
        uint256 effStake;
    }

    // ---------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------

    /// @notice Emitted when a validator registers; the new bond takes `seat` in the same call.
    /// @param bondId The new bond id.
    /// @param owner The bond owner, the caller.
    /// @param ckAddr The consensus key's address, keccak256(ckX ‖ ckY)[12:].
    /// @param ckPrefix The SEC1 prefix of the consensus key.
    /// @param ckX The X coordinate of the consensus key.
    /// @param amount The stake pulled from the owner.
    /// @param seat The seat the bond takes.
    event Registered(
        uint256 indexed bondId,
        address indexed owner,
        address indexed ckAddr,
        uint8 ckPrefix,
        bytes32 ckX,
        uint256 amount,
        uint8 seat
    );

    /// @notice Emitted when an owner adds stake to a bond.
    /// @param bondId The bond id.
    /// @param amount The added TAIKO base units.
    event TopUpDeposited(uint256 indexed bondId, uint256 amount);

    /// @notice Emitted when the bond owner sets an exit.
    /// @param bondId The bond id.
    /// @param exitHeight The exit height, the current L2 block number.
    event ExitRequested(uint256 indexed bondId, uint256 exitHeight);

    /// @notice Emitted when a bond is withdrawn.
    /// @param bondId The bond id.
    /// @param to The recipient; zero when nothing is paid.
    /// @param amount The stake paid out.
    event Withdrawn(uint256 indexed bondId, address indexed to, uint256 amount);

    /// @notice Emitted when a top-up gives a seatless bond a seat.
    /// @param bondId The bond id.
    /// @param seat The seat the bond takes.
    event SeatTaken(uint256 indexed bondId, uint8 seat);

    /// @notice Emitted when `requestExit`, `slashDoubleSign`, `forfeit` or `setMinStake` releases a
    /// seat; seats released in `onBlockStart` are not reported.
    /// @param bondId The bond id.
    /// @param seat The seat the bond releases.
    event SeatReleased(uint256 indexed bondId, uint8 seat);

    /// @notice Emitted when double-sign evidence slashes a bond.
    /// @param bondId The bond id.
    /// @param reporter The caller, who receives the bounty.
    /// @param slashed The slashed stake, the bond's whole effStake.
    /// @param bounty The part of `slashed` paid to the reporter.
    /// @param generation The votes' recovery generation.
    /// @param height The votes' height.
    /// @param round The votes' round.
    /// @param voteType The votes' type.
    event DoubleSignSlashed(
        uint256 indexed bondId,
        address indexed reporter,
        uint256 slashed,
        uint256 bounty,
        uint48 generation,
        uint64 height,
        uint32 round,
        uint8 voteType
    );

    /// @notice Emitted when the DAO deducts principal and forces an exit (spec 4.4).
    /// @param bondId The bond id.
    /// @param incidentId The DAO's attribution identifier; not globally unique.
    /// @param balanceBefore The bond's effStake at execution.
    /// @param penalty The amount sent to slashSink.
    event Forfeited(
        uint256 indexed bondId, bytes32 incidentId, uint256 balanceBefore, uint256 penalty
    );

    /// @notice Emitted by `setMinStake` and by `init`.
    /// @param value The new `minStake`.
    event MinStakeUpdated(uint256 value);

    /// @notice Emitted when the registrar allows or disallows a consensus key.
    /// @param ckAddr The consensus key's address.
    /// @param allowed Whether the key may take a seat.
    event KeyAllowedSet(address indexed ckAddr, bool allowed);

    // ---------------------------------------------------------------
    // External Functions
    // ---------------------------------------------------------------

    /// @notice Registers a consensus key with a stake pulled from the caller, who becomes the bond
    /// owner; the new bond takes the lowest empty seat (spec 4.1).
    /// @dev With a nonzero `registrar`, only a key it allowed can register.
    /// @param _publicKey The 33-byte SEC1 compressed consensus key.
    /// @param _amount The stake, approved by the caller.
    /// @param _popSig The key's 65-byte signature over `registerDigest(msg.sender)`.
    /// @return bondId_ The new bond id.
    function register(
        bytes calldata _publicKey,
        uint256 _amount,
        bytes calldata _popSig
    )
        external
        returns (uint256 bondId_);

    /// @notice Adds stake to a bond's effStake at once (spec 4.1).
    /// @dev Only the bond owner, with no exit set. A seatless bond reaching minStake takes a seat;
    /// with a nonzero `registrar`, only if its key is allowed.
    /// @param _bondId The bond id.
    /// @param _amount The positive TAIKO base units approved to this contract.
    function topUp(uint256 _bondId, uint256 _amount) external;

    /// @notice Sets a bond's exit at the current L2 block and releases its seat (spec 4.1).
    /// @dev Only the bond owner, with no exit set.
    /// @param _bondId The bond id.
    function requestExit(uint256 _bondId) external;

    /// @notice Withdraws a bond once the withdrawal delay has passed since its exit (spec 4.1).
    /// @dev With a positive effStake only the owner may call it; with zero effStake anyone may.
    /// @param _bondId The bond id.
    /// @param _to The recipient of the stake; unused when nothing is paid.
    function withdraw(uint256 _bondId, address _to) external;

    /// @notice Slashes a bond's whole stake for a same-round double sign (spec 4.1).
    /// @dev Callable by anyone, including the owner or signer, who receives the same bounty.
    /// @param _bondId The bond id.
    /// @param _voteA One vote.
    /// @param _voteB The conflicting vote.
    function slashDoubleSign(
        uint256 _bondId,
        Vote calldata _voteA,
        Vote calldata _voteB
    )
        external;

    /// @notice Deducts a fixed fraction of a bond's principal and forces its exit (spec 4.4).
    /// @dev Only the owner, the DAO on L2. No nonce: it stays executable until `_validUntil`.
    /// @param _bondId The bond id, including one with an exit set.
    /// @param _incidentId The published attribution identifier.
    /// @param _validUntil The inclusive deadline, an L2 Unix timestamp in seconds.
    function forfeit(uint256 _bondId, bytes32 _incidentId, uint256 _validUntil) external;

    /// @notice Sets `minStake` and releases, in ascending seat order, the seat of every seated bond
    /// whose effStake is below the new value.
    /// @dev Only the owner, the DAO on L2; applies at once. As after a missed-signature release, a
    /// released bond has no exit set and can take a seat again through `topUp`, as long as its key
    /// may take a seat. Lowering the value seats nobody. 2^256 - 1 releases every seat and stops
    /// registration. The candidate snapshot changes only at the next full store.
    /// @param _minStake The new minimum stake in token base units; at least `vpUnit`.
    function setMinStake(uint256 _minStake) external;

    /// @notice Allows or disallows a consensus key to take a seat.
    /// @dev Only `registrar`, so nobody while it is zero. Moves no seat and sets no exit: a
    /// disallowed key keeps a seat it holds, but cannot take one through `register` or `topUp`
    /// until allowed again. An upgrade that changes `registrar`, even back to an earlier one,
    /// clears every flag.
    /// @param _ckAddr The consensus key's address, keccak256(ckX ‖ ckY)[12:].
    /// @param _allowed Whether the key may take a seat.
    function setKeyAllowed(address _ckAddr, bool _allowed) external;

    /// @notice The block-start call: counts missed signatures, applies their penalties and
    /// releases, updates the snapshot height and refreshes the candidate when due (spec 4.2).
    /// @dev Only the system caller 0xfffffffffffffffffffffffffffffffffffffffe, at the start of
    /// every Etna block. Emits no events. A revert leaves the block valid.
    /// @param _generation The block's recovery generation.
    /// @param _missBitmap The block's missed-signature bitmap; bit s is seat s.
    function onBlockStart(uint48 _generation, uint128 _missBitmap) external;

    /// @notice Returns the bond a consensus key address was registered with.
    /// @param _ckAddr The consensus key's address.
    /// @return registered_ Whether the key was ever registered; never cleared.
    /// @return bondId_ The bond id; 0 for an unused key.
    function bondForKey(address _ckAddr) external view returns (bool registered_, uint256 bondId_);

    /// @notice Returns the seat a bond holds.
    /// @param _bondId The bond id.
    /// @return holdsSeat_ Whether the bond holds a seat.
    /// @return seat_ The seat; 0 if none.
    function seatOfBond(uint256 _bondId) external view returns (bool holdsSeat_, uint8 seat_);

    /// @notice Returns the bond holding a seat.
    /// @param _seat The seat.
    /// @return occupied_ Whether a bond holds the seat.
    /// @return bondId_ The bond id; 0 if none.
    function bondInSeat(uint8 _seat) external view returns (bool occupied_, uint256 bondId_);

    /// @notice Returns the candidate snapshot that `onBlockStart` last wrote (spec 4.2).
    /// @return height_ `snapshotHeight`.
    /// @return totalStake_ `snapshotTotalStake`, the sum of the records' effStake.
    /// @return members_ The occupied snapshot seat records, in ascending seat order.
    function snapshot()
        external
        view
        returns (uint256 height_, uint256 totalStake_, SeatMember[] memory members_);

    /// @notice Returns the EIP-712 digest a registration's proof of possession signs.
    /// @param _owner The bond owner.
    /// @return The digest.
    function registerDigest(address _owner) external view returns (bytes32);

    /// @notice Returns the number of bonds issued, which is the next bond id.
    /// @return The bond count.
    function bondCount() external view returns (uint256);

    /// @notice Returns a bond's record.
    /// @param _bondId The bond id.
    /// @return The bond; all zero for an id never issued.
    function bondAt(uint256 _bondId) external view returns (Bond memory);

    /// @notice Returns a bond id's lifetime forfeiture flag (spec 4.4).
    /// @param _bondId The bond id.
    /// @return Whether forfeiture already executed for this bond.
    function forfeited(uint256 _bondId) external view returns (bool);

    /// @notice Returns a seat's count of consecutive missed signatures (spec 4.2).
    /// @param _seat The seat.
    /// @return The miss count.
    function missCount(uint8 _seat) external view returns (uint16);

    /// @notice Returns the generation `onBlockStart` last stored.
    /// @return The generation; zero before the first call.
    function lastGeneration() external view returns (uint48);

    /// @notice Returns the staking token.
    /// @return The token address.
    function token() external view returns (address);

    /// @notice Returns the L1 chain id that the double-sign chain domain binds.
    /// @return The L1 chain id.
    function l1ChainId() external view returns (uint256);

    /// @notice Returns the Etna Inbox proxy on L1 that the double-sign chain domain binds.
    /// @return The Inbox address.
    function inbox() external view returns (address);

    /// @notice Returns the least stake of a registration and the least effStake of a seated bond,
    /// as `init` or `setMinStake` last set it.
    /// @return The minimum stake in token base units.
    function minStake() external view returns (uint256);

    /// @notice Returns whether `registrar` allowed a consensus key to take a seat since the last
    /// upgrade that changed `registrar`.
    /// @param _ckAddr The consensus key's address.
    /// @return The stored flag, which is ignored while `registrar` is zero.
    function keyAllowed(address _ckAddr) external view returns (bool);

    /// @notice Returns the token base units per unit of voting power.
    /// @return The voting power unit.
    function vpUnit() external view returns (uint256);

    /// @notice Returns the number of seats.
    /// @return The seat count.
    function nMax() external view returns (uint256);

    /// @notice Returns the missed-signature streak whose every multiple is penalized.
    /// @return The miss limit.
    function missLimit() external view returns (uint256);

    /// @notice Returns the missed-signature penalty in basis points of effStake.
    /// @return The penalty rate.
    function missSlashBps() external view returns (uint256);

    /// @notice Returns the consecutive missed signatures at which a seated bond releases its seat.
    /// @return The miss release limit.
    function missReleaseLimit() external view returns (uint256);

    /// @notice Returns the L2 blocks from a bond's exit height until it can be withdrawn.
    /// @return The withdrawal delay.
    function withdrawalDelay() external view returns (uint256);

    /// @notice Returns the reporter's share of a double-sign slash in basis points.
    /// @return The bounty rate.
    function slashBountyBps() external view returns (uint256);

    /// @notice Returns the receiver of slashed stake, penalties and forfeitures.
    /// @return The slash sink.
    function slashSink() external view returns (address);

    /// @notice Returns the responsibility-forfeiture rate in basis points.
    /// @return The forfeiture rate.
    function forfeitBps() external view returns (uint256);

    /// @notice Returns the address that manages the consensus-key allowlist.
    /// @return The registrar; zero if every key may take a seat.
    function registrar() external view returns (address);

    // ---------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------

    error InvalidConfig();
    error SlashSinkIsToken();
    error StakeTooLow();
    error KeyAlreadyUsed();
    error KeyNotAllowed();
    error NoEmptySeat();
    error UnknownBond();
    error NotBondOwner();
    error BondWithdrawn();
    error ExitAlreadySet();
    error ExitNotSet();
    error InvalidExitHeight();
    error WithdrawalNotReady();
    error ZeroAmount();
    error InvalidRecipient();
    error InvalidVote();
    error NotDoubleSign();
    error FutureGeneration();
    error NothingToSlash();
    error NothingToForfeit();
    error AlreadyForfeited();
    error AuthorizationExpired();
    error NotSystemCaller();
    error NotRegistrar();
}
