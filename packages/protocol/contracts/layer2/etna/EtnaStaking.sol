// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEtnaStaking } from "./iface/IEtnaStaking.sol";
import { LibCometVote } from "./libs/LibCometVote.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { LibBit } from "solady/src/utils/LibBit.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";

import "./EtnaStaking_Layout.sol"; // DO NOT DELETE

/// @title EtnaStaking
/// @notice The L2 staking contract of an Etna chain; see `IEtnaStaking`.
/// @custom:security-contact security@taiko.xyz
contract EtnaStaking is EssentialContract, IEtnaStaking {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------
    // Structs
    // ---------------------------------------------------------------

    struct SeatRef {
        bool holdsSeat;
        uint8 seat;
    }

    struct SnapshotRecord {
        bytes32 ckX;
        uint8 ckPrefix;
        uint64 power;
    }

    /// @custom:storage-location erc7201:taiko.etna.staking
    struct StakingStorage {
        /// @dev Slot T.
        uint256 snapshotHeight;
        /// @dev Slot T + 1.
        uint256 snapshotTotalStake;
        /// @dev Slot T + 2.
        mapping(address ckAddr => SeatRef seatRef) keySeat;
        /// @dev Slots T + 3 to T + 258: record s at T + 3 + 2s.
        SnapshotRecord[128] records;
        mapping(address ckAddr => uint256 bondIdPlusOne) keyBond;
        mapping(uint256 bondId => Bond bond) bonds;
        uint256 bondCount;
        uint256[128] seatBond;
        uint16[128] missCounts;
        uint128 occupied;
        uint48 lastGeneration;
        uint48 lastFullStoreHeight;
        mapping(uint256 bondId => bool forfeited) forfeited;
        uint256 minStake;
        /// @dev Bit s is set only if record s still describes the live seat. Zero on upgrade.
        uint128 cleanSeats;
        /// @dev Keyed by `allowlistEpoch`, so an upgrade that changes the registrar starts from an
        /// empty list, even when it returns to an earlier registrar.
        mapping(uint256 epoch => mapping(address ckAddr => bool allowed)) allowedKeys;
        uint256 allowlistEpoch;
    }

    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------

    /// @notice The `exitHeight` of a bond with no exit set.
    uint48 public constant NO_EXIT = type(uint48).max;

    /// @notice The only caller of `onBlockStart`.
    address public constant SYSTEM_CALLER = 0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE;

    /// @notice The number of snapshot seat records, and the largest `nMax`.
    uint256 public constant MAX_SEATS = 128;

    /// @dev Absolute block interval between full candidate stores (spec 4.2).
    uint256 private constant _STORE_INTERVAL = 128;

    /// @dev `erc7201("taiko.etna.staking")`.
    bytes32 private constant _STORAGE_SLOT =
        0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00;

    /// @dev The least `vpUnit`: ceil(10^27 / floor((2^63 - 1) / 8)), so that the power of all
    /// seated bonds together stays within CometBFT's total voting power limit.
    uint256 private constant _MIN_VP_UNIT = 867_361_738;

    uint256 private constant _BPS = 10_000;

    uint256 private constant _DELAY_BOUND = 2 ** 48;

    bytes32 private constant _DOMAIN_TYPEHASH = keccak256(
        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );

    bytes32 private constant _NAME_HASH = keccak256("EtnaStaking");

    bytes32 private constant _VERSION_HASH = keccak256("1");

    bytes32 private constant _REGISTER_TYPEHASH = keccak256("Register(address owner)");

    // ---------------------------------------------------------------
    // Immutable Variables
    // ---------------------------------------------------------------

    /// @inheritdoc IEtnaStaking
    address public immutable override token;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override l1ChainId;

    /// @inheritdoc IEtnaStaking
    address public immutable override inbox;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override vpUnit;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override nMax;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override missLimit;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override missSlashBps;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override missReleaseLimit;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override withdrawalDelay;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override slashBountyBps;

    /// @inheritdoc IEtnaStaking
    address public immutable override slashSink;

    /// @inheritdoc IEtnaStaking
    uint256 public immutable override forfeitBps;

    /// @inheritdoc IEtnaStaking
    address public immutable override registrar;

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @notice Sets the staking contract's immutable parameters.
    /// @param _config The configuration.
    constructor(Config memory _config) {
        require(
            _config.token != address(0) && _config.inbox != address(0)
                && _config.slashSink != address(0) && _config.l1ChainId != 0,
            InvalidConfig()
        );
        require(_config.slashSink != _config.token, SlashSinkIsToken());
        require(_config.nMax != 0 && _config.nMax <= MAX_SEATS, InvalidConfig());
        require(_config.vpUnit >= _MIN_VP_UNIT, InvalidConfig());
        require(
            _config.missLimit != 0 && _config.missLimit <= _config.missReleaseLimit
                && _config.missReleaseLimit <= type(uint16).max,
            InvalidConfig()
        );
        require(_config.missSlashBps != 0 && _config.missSlashBps <= _BPS, InvalidConfig());
        require(_config.slashBountyBps < _BPS, InvalidConfig());
        require(_config.forfeitBps != 0 && _config.forfeitBps <= _BPS, InvalidConfig());
        require(
            _config.withdrawalDelay != 0 && _config.withdrawalDelay < _DELAY_BOUND, InvalidConfig()
        );

        token = _config.token;
        l1ChainId = _config.l1ChainId;
        inbox = _config.inbox;
        vpUnit = _config.vpUnit;
        nMax = _config.nMax;
        missLimit = _config.missLimit;
        missSlashBps = _config.missSlashBps;
        missReleaseLimit = _config.missReleaseLimit;
        withdrawalDelay = _config.withdrawalDelay;
        slashBountyBps = _config.slashBountyBps;
        slashSink = _config.slashSink;
        forfeitBps = _config.forfeitBps;
        registrar = _config.registrar;
    }

    // ---------------------------------------------------------------
    // External & Public Functions
    // ---------------------------------------------------------------

    /// @notice Initializes `minStake` and the owner, the DAO's execution address on L2.
    /// @param _owner The owner; `msg.sender` if zero.
    /// @param _minStake The initial `minStake`, at least `vpUnit`.
    function init(address _owner, uint256 _minStake) external initializer {
        __Essential_init(_owner);
        _setMinStake(_stakingStorage(), _minStake);
    }

    /// @inheritdoc IEtnaStaking
    function register(
        bytes calldata _publicKey,
        uint256 _amount,
        bytes calldata _popSig
    )
        external
        nonReentrant
        returns (uint256 bondId_)
    {
        require(_amount >= _stakingStorage().minStake, StakeTooLow());
        (uint8 prefix, bytes32 x, bytes32 y) = LibEtnaKeys.parsePublicKey(_publicKey);
        address ckAddr = LibEtnaKeys.ckAddr(x, y);
        require(
            LibEtnaKeys.recoverSigner(registerDigest(msg.sender), _popSig) == ckAddr,
            LibEtnaKeys.InvalidSignature()
        );

        bondId_ = _issueBond(prefix, x, ckAddr, _amount);
        IERC20(token).safeTransferFrom(msg.sender, address(this), _amount);
    }

    /// @inheritdoc IEtnaStaking
    function topUp(uint256 _bondId, uint256 _amount) external nonReentrant {
        StakingStorage storage $ = _stakingStorage();
        Bond storage bond = _ownedBond($, _bondId);
        require(bond.exitHeight == NO_EXIT, ExitAlreadySet());
        require(_amount != 0, ZeroAmount());

        uint256 effStake = bond.effStake + _amount;
        bond.effStake = effStake;
        emit TopUpDeposited(_bondId, _amount);
        if (bond.holdsSeat) {
            $.cleanSeats &= ~(uint128(1) << bond.seat);
        } else if (effStake >= $.minStake) {
            emit SeatTaken(_bondId, _takeSeat($, _bondId, bond, _ckAddrOf(bond)));
        }
        IERC20(token).safeTransferFrom(msg.sender, address(this), _amount);
    }

    /// @inheritdoc IEtnaStaking
    function requestExit(uint256 _bondId) external nonReentrant {
        StakingStorage storage $ = _stakingStorage();
        Bond storage bond = _ownedBond($, _bondId);
        require(bond.exitHeight == NO_EXIT, ExitAlreadySet());
        require(block.number < NO_EXIT, InvalidExitHeight());

        bond.exitHeight = uint48(block.number);
        emit ExitRequested(_bondId, block.number);
        if (bond.holdsSeat) emit SeatReleased(_bondId, _releaseSeat($, bond, _ckAddrOf(bond)));
    }

    /// @inheritdoc IEtnaStaking
    function withdraw(uint256 _bondId, address _to) external nonReentrant {
        Bond storage bond = _unwithdrawnBond(_stakingStorage(), _bondId);
        uint256 exitHeight = bond.exitHeight;
        require(exitHeight != NO_EXIT, ExitNotSet());
        require(block.number >= exitHeight + withdrawalDelay, WithdrawalNotReady());
        uint256 amount = bond.effStake;
        if (amount != 0) {
            require(bond.owner == msg.sender, NotBondOwner());
            require(_to != address(0), InvalidRecipient());
        }

        bond.owner = address(0);
        bond.withdrawn = true;
        bond.effStake = 0;
        if (amount == 0) {
            emit Withdrawn(_bondId, address(0), 0);
        } else {
            emit Withdrawn(_bondId, _to, amount);
            IERC20(token).safeTransfer(_to, amount);
        }
    }

    /// @inheritdoc IEtnaStaking
    function slashDoubleSign(
        uint256 _bondId,
        Vote calldata _voteA,
        Vote calldata _voteB
    )
        external
        nonReentrant
    {
        Vote memory a = _voteA;
        Vote memory b = _voteB;
        LibCometVote.checkRanges(a);
        LibCometVote.checkRanges(b);
        require(
            a.voteType == b.voteType && a.height == b.height && a.round == b.round
                && a.generation == b.generation && !LibCometVote.sameBlockId(a, b),
            NotDoubleSign()
        );
        StakingStorage storage $ = _stakingStorage();
        require(a.generation <= $.lastGeneration, FutureGeneration());
        Bond storage bond = _unwithdrawnBond($, _bondId);
        uint256 slashed = bond.effStake;
        require(slashed != 0, NothingToSlash());

        bytes memory cometChainId = LibCometVote.chainId(
            LibCometVote.chainDomain(l1ChainId, block.chainid, inbox, a.generation)
        );
        address signer = _voteSigner(a, cometChainId);
        require(
            _voteSigner(b, cometChainId) == signer && $.keyBond[signer] == _bondId + 1,
            LibEtnaKeys.InvalidSignature()
        );

        bond.effStake = 0;
        _forceExit(bond);
        uint256 bounty = Math.mulDiv(slashed, slashBountyBps, _BPS);
        emit DoubleSignSlashed(
            _bondId, msg.sender, slashed, bounty, a.generation, a.height, a.round, a.voteType
        );
        if (bond.holdsSeat) emit SeatReleased(_bondId, _releaseSeat($, bond, signer));

        if (bounty != 0) IERC20(token).safeTransfer(msg.sender, bounty);
        IERC20(token).safeTransfer(slashSink, slashed - bounty);
    }

    /// @inheritdoc IEtnaStaking
    function forfeit(
        uint256 _bondId,
        bytes32 _incidentId,
        uint256 _validUntil
    )
        external
        onlyOwner
        nonReentrant
    {
        StakingStorage storage $ = _stakingStorage();
        Bond storage bond = _unwithdrawnBond($, _bondId);
        require(!$.forfeited[_bondId], AlreadyForfeited());
        require(block.timestamp <= _validUntil, AuthorizationExpired());
        uint256 balance = bond.effStake;
        require(balance != 0, NothingToForfeit());

        uint256 penalty = Math.mulDiv(balance, forfeitBps, _BPS, Math.Rounding.Up);
        bond.effStake = balance - penalty;
        $.forfeited[_bondId] = true;
        _forceExit(bond);
        emit Forfeited(_bondId, _incidentId, balance, penalty);
        if (bond.holdsSeat) emit SeatReleased(_bondId, _releaseSeat($, bond, _ckAddrOf(bond)));

        IERC20(token).safeTransfer(slashSink, penalty);
    }

    /// @inheritdoc IEtnaStaking
    function setMinStake(uint256 _minStake) external onlyOwner nonReentrant {
        _setMinStake(_stakingStorage(), _minStake);
    }

    /// @inheritdoc IEtnaStaking
    function setKeyAllowed(address _ckAddr, bool _allowed) external {
        require(msg.sender == registrar, NotRegistrar());
        StakingStorage storage $ = _stakingStorage();
        $.allowedKeys[$.allowlistEpoch][_ckAddr] = _allowed;
        emit KeyAllowedSet(_ckAddr, _allowed);
    }

    /// @inheritdoc IEtnaStaking
    function onBlockStart(uint48 _generation, uint128 _missBitmap) external nonReentrant {
        require(msg.sender == SYSTEM_CALLER, NotSystemCaller());
        StakingStorage storage $ = _stakingStorage();
        uint256 last = $.lastFullStoreHeight;
        bool due = last == 0 || $.lastGeneration != _generation
            || block.number / _STORE_INTERVAL > last / _STORE_INTERVAL;
        $.lastGeneration = _generation;

        uint128 missed = _missBitmap & $.occupied;
        _countMisses($, missed);
        uint256 penalties = _penalizeAndRelease($, missed);
        $.snapshotHeight = block.number;
        if (due) _writeSnapshot($);
        if (penalties != 0) IERC20(token).safeTransfer(slashSink, penalties);
    }

    /// @inheritdoc IEtnaStaking
    function bondForKey(address _ckAddr) external view returns (bool registered_, uint256 bondId_) {
        return _lookup(_stakingStorage().keyBond[_ckAddr]);
    }

    /// @inheritdoc IEtnaStaking
    function seatOfBond(uint256 _bondId) external view returns (bool holdsSeat_, uint8 seat_) {
        Bond storage bond = _stakingStorage().bonds[_bondId];
        if (bond.holdsSeat) return (true, bond.seat);
    }

    /// @inheritdoc IEtnaStaking
    function bondInSeat(uint8 _seat) external view returns (bool occupied_, uint256 bondId_) {
        if (_seat < nMax) return _lookup(_stakingStorage().seatBond[_seat]);
    }

    /// @inheritdoc IEtnaStaking
    function snapshot()
        external
        view
        returns (uint256 height_, uint256 totalStake_, SeatMember[] memory members_)
    {
        StakingStorage storage $ = _stakingStorage();
        height_ = $.snapshotHeight;
        totalStake_ = $.snapshotTotalStake;
        members_ = new SeatMember[](MAX_SEATS);
        uint256 count;
        for (uint256 seat; seat < MAX_SEATS; ++seat) {
            SnapshotRecord memory record = $.records[seat];
            if (record.ckX == 0 && record.ckPrefix == 0 && record.power == 0) continue;
            members_[count++] = SeatMember({
                seat: uint8(seat), ckPrefix: record.ckPrefix, ckX: record.ckX, power: record.power
            });
        }
        assembly ("memory-safe") {
            mstore(members_, count)
        }
    }

    /// @inheritdoc IEtnaStaking
    function bondCount() external view returns (uint256) {
        return _stakingStorage().bondCount;
    }

    /// @inheritdoc IEtnaStaking
    function bondAt(uint256 _bondId) external view returns (Bond memory) {
        return _stakingStorage().bonds[_bondId];
    }

    /// @inheritdoc IEtnaStaking
    function forfeited(uint256 _bondId) external view returns (bool) {
        return _stakingStorage().forfeited[_bondId];
    }

    /// @inheritdoc IEtnaStaking
    function missCount(uint8 _seat) external view returns (uint16) {
        return _seat < MAX_SEATS ? _stakingStorage().missCounts[_seat] : 0;
    }

    /// @inheritdoc IEtnaStaking
    function lastGeneration() external view returns (uint48) {
        return _stakingStorage().lastGeneration;
    }

    /// @inheritdoc IEtnaStaking
    function minStake() external view returns (uint256) {
        return _stakingStorage().minStake;
    }

    /// @inheritdoc IEtnaStaking
    function keyAllowed(address _ckAddr) external view returns (bool) {
        StakingStorage storage $ = _stakingStorage();
        return $.allowedKeys[$.allowlistEpoch][_ckAddr];
    }

    /// @inheritdoc IEtnaStaking
    function registerDigest(address _owner) public view returns (bytes32) {
        bytes32 domainSeparator = keccak256(
            abi.encode(_DOMAIN_TYPEHASH, _NAME_HASH, _VERSION_HASH, block.chainid, address(this))
        );
        bytes32 structHash = keccak256(abi.encode(_REGISTER_TYPEHASH, _owner));
        return keccak256(abi.encodePacked(hex"1901", domainSeparator, structHash));
    }

    // ---------------------------------------------------------------
    // Internal Functions
    // ---------------------------------------------------------------

    /// @dev A new implementation may derive different powers even for unchanged seats, and one
    /// with another registrar starts from an empty allowlist.
    function _authorizeUpgrade(address _implementation) internal override {
        super._authorizeUpgrade(_implementation);
        StakingStorage storage $ = _stakingStorage();
        delete $.cleanSeats;
        if (IEtnaStaking(_implementation).registrar() != registrar) ++$.allowlistEpoch;
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Returns the staking storage at T.
    /// @return $ The staking storage.
    function _stakingStorage() private pure returns (StakingStorage storage $) {
        assembly {
            $.slot := _STORAGE_SLOT
        }
    }

    /// @dev Returns an issued bond that was not withdrawn.
    /// @param $ The staking storage.
    /// @param _bondId The bond id.
    /// @return bond_ The bond.
    function _unwithdrawnBond(
        StakingStorage storage $,
        uint256 _bondId
    )
        private
        view
        returns (Bond storage bond_)
    {
        require(_bondId < $.bondCount, UnknownBond());
        bond_ = $.bonds[_bondId];
        require(!bond_.withdrawn, BondWithdrawn());
    }

    /// @dev Returns an issued, unwithdrawn bond that the caller owns.
    /// @param $ The staking storage.
    /// @param _bondId The bond id.
    /// @return bond_ The bond.
    function _ownedBond(
        StakingStorage storage $,
        uint256 _bondId
    )
        private
        view
        returns (Bond storage bond_)
    {
        bond_ = _unwithdrawnBond($, _bondId);
        require(bond_.owner == msg.sender, NotBondOwner());
    }

    /// @dev Issues the next bond id to a key never registered before and seats it.
    /// @param _ckPrefix The key's SEC1 prefix.
    /// @param _ckX The key's X coordinate.
    /// @param _ckAddr The key's address.
    /// @param _amount The stake, at least `minStake`.
    /// @return bondId_ The new bond id.
    function _issueBond(
        uint8 _ckPrefix,
        bytes32 _ckX,
        address _ckAddr,
        uint256 _amount
    )
        private
        returns (uint256 bondId_)
    {
        StakingStorage storage $ = _stakingStorage();
        require($.keyBond[_ckAddr] == 0, KeyAlreadyUsed());
        bondId_ = $.bondCount++;
        $.keyBond[_ckAddr] = bondId_ + 1;
        Bond storage bond = $.bonds[bondId_];
        bond.owner = msg.sender;
        bond.ckPrefix = _ckPrefix;
        bond.exitHeight = NO_EXIT;
        bond.ckX = _ckX;
        bond.effStake = _amount;
        uint8 seat = _takeSeat($, bondId_, bond, _ckAddr);
        emit Registered(bondId_, msg.sender, _ckAddr, _ckPrefix, _ckX, _amount, seat);
    }

    /// @dev Gives a seatless bond the lowest empty seat.
    /// @param $ The staking storage.
    /// @param _bondId The bond id.
    /// @param _bond The bond, which holds no seat.
    /// @param _ckAddr The bond's consensus key address.
    /// @return seat_ The seat taken.
    function _takeSeat(
        StakingStorage storage $,
        uint256 _bondId,
        Bond storage _bond,
        address _ckAddr
    )
        private
        returns (uint8 seat_)
    {
        require(
            registrar == address(0) || $.allowedKeys[$.allowlistEpoch][_ckAddr], KeyNotAllowed()
        );
        uint256 occupied = $.occupied;
        uint256 empty = ~occupied & ((uint256(1) << nMax) - 1);
        require(empty != 0, NoEmptySeat());
        seat_ = uint8(LibBit.ffs(empty));

        $.occupied = uint128(occupied | uint256(1) << seat_);
        $.cleanSeats &= ~(uint128(1) << seat_);
        $.seatBond[seat_] = _bondId + 1;
        $.keySeat[_ckAddr] = SeatRef({ holdsSeat: true, seat: seat_ });
        $.missCounts[seat_] = 0;
        _bond.holdsSeat = true;
        _bond.seat = seat_;
    }

    /// @dev Releases a bond's seat.
    /// @param $ The staking storage.
    /// @param _bond The bond, which holds a seat.
    /// @param _ckAddr The bond's consensus key address.
    /// @return seat_ The seat released.
    function _releaseSeat(
        StakingStorage storage $,
        Bond storage _bond,
        address _ckAddr
    )
        private
        returns (uint8 seat_)
    {
        seat_ = _bond.seat;
        $.occupied &= ~uint128(uint256(1) << seat_);
        $.cleanSeats &= ~(uint128(1) << seat_);
        delete $.seatBond[seat_];
        delete $.keySeat[_ckAddr];
        delete $.missCounts[seat_];
        _bond.holdsSeat = false;
        _bond.seat = 0;
    }

    /// @dev Each storage word holds 16 consecutive uint16 counters. Rebuilding it from just the
    /// occupied seats that missed also resets every signer. Empty seats already have zero counts.
    /// @param $ The staking storage.
    /// @param _missed The occupied seats that missed.
    function _countMisses(StakingStorage storage $, uint128 _missed) private {
        uint16[128] storage counts = $.missCounts;
        uint256[8] storage words;
        assembly ("memory-safe") {
            words.slot := counts.slot
        }
        for (uint256 i; i < words.length; ++i) {
            uint256 old = words[i];
            uint256 updated;
            for (uint256 bits = uint16(_missed); bits != 0; bits &= bits - 1) {
                uint256 shift = LibBit.ffs(bits) * 16;
                uint16 count = uint16(old >> shift) + 1;
                updated |= uint256(count) << shift;
            }
            if (old != updated) words[i] = updated;
            _missed >>= 16;
        }
    }

    /// @dev Only a seat that missed can reach a positive multiple or the release limit.
    /// @param $ The staking storage.
    /// @param _missed The occupied seats that missed.
    /// @return total_ The sum of the penalties, owed to slashSink.
    function _penalizeAndRelease(
        StakingStorage storage $,
        uint256 _missed
    )
        private
        returns (uint256 total_)
    {
        uint128 changed;
        for (; _missed != 0; _missed &= _missed - 1) {
            uint256 seat = LibBit.ffs(_missed);
            uint256 count = $.missCounts[seat];
            bool penalize = count % missLimit == 0;
            if (!penalize && count < missReleaseLimit) continue;
            Bond storage bond = $.bonds[$.seatBond[seat] - 1];
            uint256 effStake = bond.effStake;
            if (penalize) {
                uint256 penalty = Math.mulDiv(effStake, missSlashBps, _BPS, Math.Rounding.Up);
                effStake -= penalty;
                bond.effStake = effStake;
                total_ += penalty;
            }
            if (count >= missReleaseLimit || effStake < $.minStake) {
                _releaseSeat($, bond, _ckAddrOf(bond));
            } else {
                changed |= uint128(1) << uint8(seat);
            }
        }
        if (changed != 0) $.cleanSeats &= ~changed;
    }

    /// @dev Stores `minStake` and releases, in ascending seat order and without setting an exit,
    /// every seat whose bond's effStake is below it.
    /// @param $ The staking storage.
    /// @param _minStake The new `minStake`, at least `vpUnit`.
    function _setMinStake(StakingStorage storage $, uint256 _minStake) private {
        require(_minStake >= vpUnit, InvalidConfig());
        $.minStake = _minStake;
        emit MinStakeUpdated(_minStake);
        for (uint256 seats = $.occupied; seats != 0; seats &= seats - 1) {
            uint256 bondId = $.seatBond[LibBit.ffs(seats)] - 1;
            Bond storage bond = $.bonds[bondId];
            if (bond.effStake < _minStake) {
                emit SeatReleased(bondId, _releaseSeat($, bond, _ckAddrOf(bond)));
            }
        }
    }

    /// @dev Repeated changes to one seat coalesce until the next full store. Sum the exact live
    /// stakes when anything changed, since rounded voting powers cannot reconstruct the total.
    /// @param $ The staking storage.
    function _writeSnapshot(StakingStorage storage $) private {
        $.lastFullStoreHeight = SafeCast.toUint48(block.number);
        uint256 dirty = ~$.cleanSeats;
        if (dirty == 0) return;
        uint256 occupied = $.occupied;
        uint256 totalStake;
        for (uint256 seat; seat < nMax; ++seat) {
            uint256 bit = 1 << seat;
            if ((occupied & bit) == 0) {
                if ((dirty & bit) != 0) delete $.records[seat];
                continue;
            }
            Bond storage bond = $.bonds[$.seatBond[seat] - 1];
            uint256 effStake = bond.effStake;
            totalStake += effStake;
            if ((dirty & bit) == 0) continue;
            $.records[seat] = SnapshotRecord({
                ckX: bond.ckX, ckPrefix: bond.ckPrefix, power: SafeCast.toUint64(effStake / vpUnit)
            });
        }
        $.snapshotTotalStake = totalStake;
        $.cleanSeats = type(uint128).max;
    }

    /// @dev Sets a bond's exit height to min(exitHeight, block.number).
    /// @param _bond The bond.
    function _forceExit(Bond storage _bond) private {
        if (block.number < _bond.exitHeight) _bond.exitHeight = uint48(block.number);
    }

    /// @dev Returns the address that signed a vote under `_cometChainId`.
    /// @param _vote The vote.
    /// @param _cometChainId The CometBFT chain id the vote must be signed under.
    /// @return The signer, never zero.
    function _voteSigner(
        Vote memory _vote,
        bytes memory _cometChainId
    )
        private
        pure
        returns (address)
    {
        return LibEtnaKeys.recoverSigner(
            keccak256(LibCometVote.signBytes(_vote, _cometChainId)), _vote.signature
        );
    }

    /// @dev Returns a bond's consensus key address.
    /// @param _bond The bond.
    /// @return The key address.
    function _ckAddrOf(Bond storage _bond) private view returns (address) {
        bytes32 x = _bond.ckX;
        return LibEtnaKeys.ckAddr(x, LibEtnaKeys.decompress(_bond.ckPrefix, x));
    }

    /// @dev Decodes a stored bond id + 1.
    /// @param _bondIdPlusOne The stored value; 0 if none.
    /// @return found_ Whether it names a bond.
    /// @return bondId_ The bond id; 0 if none.
    function _lookup(uint256 _bondIdPlusOne) private pure returns (bool found_, uint256 bondId_) {
        if (_bondIdPlusOne != 0) return (true, _bondIdPlusOne - 1);
    }
}
