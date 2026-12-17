// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { LibSort } from "solady/src/utils/LibSort.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @title EtnaStakingOnBlockStartGasBase
/// @notice Cold gas and storage snapshots of the proxy's block-start call.
/// @dev The measured test is a separate transaction from `setUp`, so it finds storage cold; a
/// test reads no staking or token storage before the measured call.
abstract contract EtnaStakingOnBlockStartGasBase is EtnaStakingTestBase {
    // Proxy, height, total, generation/occupancy, minStake, clean seats and 8 counter words.
    uint256 internal constant FIXED_SLOTS = 14;

    function _seatEveryBond(
        uint256 _missLimit,
        uint256 _missReleaseLimit,
        uint256 _stake
    )
        internal
    {
        IEtnaStaking.Config memory cfg = _config();
        cfg.missLimit = _missLimit;
        cfg.missReleaseLimit = _missReleaseLimit;
        staking = _deploy(cfg);
        for (uint256 pk = 1; pk <= N_MAX; ++pk) {
            _register(pk, Bob, _stake);
        }
    }

    /// @dev Measures the boundary block's call with every bit set; all 128 bonds must be penalized.
    function _measure(string memory _label, uint256 _stake) internal {
        // Each seat can touch seatBond, three bond words, keySeat and two snapshot words.
        uint256 slots = _measureCall(_label, 128, type(uint128).max);
        assertLe(slots, FIXED_SLOTS + 7 * N_MAX, "staking slot budget");
        assertEq(token.balanceOf(SLASH_SINK), N_MAX * (_stake / 10), "every bond penalized");
    }

    function _measureCall(
        string memory _label,
        uint256 _height,
        uint128 _misses
    )
        internal
        returns (uint256 slots_)
    {
        bytes memory data = abi.encodeCall(IEtnaStaking.onBlockStart, (uint48(1), _misses));
        address target = address(staking);
        vm.roll(_height);
        vm.record();
        vm.prank(SYSTEM_CALLER);
        (bool ok,) = target.call{ gas: BLOCK_START_GAS }(data);
        uint256 gasUsed = vm.snapshotGasLastCall(_label);

        assertTrue(ok, "the call succeeds within the frame");
        emit log_named_uint(_label, gasUsed);
        // Round the cold 128-penalty cost up to the next million on each fork.
        string memory fork = vm.envOr("FOUNDRY_HARDFORK", string("osaka"));
        bool amsterdam = keccak256(bytes(fork)) == keccak256("amsterdam");
        assertLt(gasUsed, amsterdam ? 33_000_000 : 8_000_000, _label);
        slots_ = _accessedSlots(target);
        uint256 tokenSlots = _accessedSlots(address(token));
        vm.snapshotValue(string.concat(_label, "_staking_slots"), slots_);
        vm.snapshotValue(string.concat(_label, "_token_slots"), tokenSlots);
        assertLe(tokenSlots, 2, "only the two mock token balances");
    }

    function _accessedSlots(address _target) private returns (uint256) {
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(_target);
        LibSort.sort(reads);
        LibSort.uniquifySorted(reads);
        LibSort.sort(writes);
        LibSort.uniquifySorted(writes);
        return LibSort.union(reads, writes).length;
    }

    function _word(uint256 _offset) internal view returns (uint256) {
        return uint256(vm.load(address(staking), bytes32(uint256(T) + _offset)));
    }
}

/// @notice Recurring costs after the first full store, with all 128 seats occupied.
contract EtnaStakingOnBlockStartStableGasTest is EtnaStakingOnBlockStartGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT, MISS_RELEASE_LIMIT, MIN_STAKE);
        _blockStart(1, 0);
    }

    function test_gas_onBlockStart_AllSign() external {
        assertLe(_measureCall("on_block_start_all_sign", 127, 0), FIXED_SLOTS);
        assertEq(_word(0), 127);
        assertEq(_word(1), N_MAX * MIN_STAKE);
    }

    function test_gas_onBlockStart_AllMissWithoutPenalty() external {
        assertLe(_measureCall("on_block_start_all_miss", 127, type(uint128).max), FIXED_SLOTS);
        assertEq(_word(0), 127);
        for (uint8 seat; seat < N_MAX; ++seat) {
            assertEq(staking.missCount(seat), 1, "one miss");
        }
        assertEq(token.balanceOf(SLASH_SINK), 0, "no penalty");
    }

    function test_gas_onBlockStart_UnchangedBoundary() external {
        assertLe(_measureCall("on_block_start_clean_boundary", 128, 0), FIXED_SLOTS);
        assertEq(_word(0), 128);
        assertEq(_word(1), N_MAX * MIN_STAKE);
        assertEq(uint48(_word(398) >> 176), 128, "full store advanced");
    }
}

/// @notice A top-up of the last seat changes the candidate at the next boundary.
contract EtnaStakingOnBlockStartOneChangeGasTest is EtnaStakingOnBlockStartGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT, MISS_RELEASE_LIMIT, MIN_STAKE);
        _blockStart(1, 0);
        _fund(Bob, VP_UNIT);
        vm.prank(Bob);
        staking.topUp(N_MAX - 1, VP_UNIT);
    }

    function test_gas_onBlockStart_DirtyBoundary() external {
        // Re-summing requires seatBond and effStake per seat. Only one record can change.
        uint256 slots = _measureCall("on_block_start_one_change", 128, 0);
        assertLe(slots, FIXED_SLOTS + 2 * N_MAX + 5);
        assertEq(_word(0), 128);
        assertEq(_word(1), N_MAX * MIN_STAKE + VP_UNIT);
        assertEq(_word(258) >> 8, MIN_STAKE / VP_UNIT + 1, "last record updated");
    }
}

/// @notice The boundary sees a released seat, a penalty, a signer and a vacated seat.
contract EtnaStakingOnBlockStartMixedGasTest is EtnaStakingOnBlockStartGasBase {
    uint128 private constant _LIMIT = 1 << 127;
    uint128 private constant _PENALTY = 1 << 16;

    function setUp() public override {
        super.setUp();
        _seatEveryBond(2, 3, 2 * MIN_STAKE);
        _blockStart(1, _LIMIT);
        _blockStart(1, _LIMIT | _PENALTY | 2);
        _requestExit(63);
    }

    function test_gas_onBlockStart_MixedBoundary() external {
        uint256 slots = _measureCall("on_block_start_mixed", 128, _LIMIT | _PENALTY | (1 << 63));
        // Only the three changed seats need more than seatBond and effStake.
        assertLe(slots, FIXED_SLOTS + 2 * N_MAX + 3 * 5);

        uint256 penalty = 2 * MIN_STAKE / 10;
        assertEq(token.balanceOf(SLASH_SINK), 2 * penalty, "no extra penalty at count three");
        _assertBondInSeat(127, false, 0, "released between penalty multiples");
        _assertBondInSeat(16, true, 16, "retained after penalty");
        assertEq(staking.missCount(1), 0, "signer reset");
        assertEq(staking.missCount(63), 0, "empty seat ignored");
        assertEq(_word(257) | _word(258), 0, "released record cleared");
        assertEq(_word(129) | _word(130), 0, "vacated record cleared");
        assertEq(_word(36) >> 8, (2 * MIN_STAKE - penalty) / VP_UNIT, "updated power");
        assertEq(_word(1), (N_MAX - 2) * 2 * MIN_STAKE - penalty, "post-release total");
    }
}

/// @title EtnaStakingOnBlockStartWorstCaseGasTest
/// @notice The worst case: missLimit 1, so every bond is penalized and keeps its seat, and the
/// 256 record words, slashSink's balance and the 8 miss-count words all go zero to nonzero.
contract EtnaStakingOnBlockStartWorstCaseGasTest is EtnaStakingOnBlockStartGasBase {
    uint256 private constant _EIP170_LIMIT = 24_576;

    bytes32 private constant _IMPLEMENTATION_SLOT =
        bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    function setUp() public override {
        super.setUp();
        _seatEveryBond(1, MISS_RELEASE_LIMIT, 2 * MIN_STAKE);
        // Checked here, not in the test: reading the words there would warm them.
        for (uint256 offset; offset < 259; ++offset) {
            assertEq(_word(offset), 0, "no snapshot before the call");
        }
    }

    function test_gas_onBlockStart_WorstCasePenaltiesKeepSeats() external {
        _measure("on_block_start_worst_case", 2 * MIN_STAKE);

        for (uint8 seat; seat < N_MAX; ++seat) {
            _assertBondInSeat(seat, true, seat, "seat kept");
            assertGt(_word(3 + 2 * uint256(seat)), 0, "record word 1 written");
            assertGt(_word(4 + 2 * uint256(seat)), 0, "record word 2 written");
        }
        assertEq(
            _word(1),
            N_MAX * (2 * MIN_STAKE - 2 * MIN_STAKE / 10),
            "the total of the reduced stakes"
        );
    }

    function test_size_EtnaStakingBelowEip170() external {
        address impl = address(uint160(uint256(vm.load(address(staking), _IMPLEMENTATION_SLOT))));
        assertGt(impl.code.length, 0, "the proxy's implementation");
        emit log_named_uint("EtnaStaking runtime bytes", impl.code.length);
        assertLe(impl.code.length, _EIP170_LIMIT, "EIP-170");
    }
}

/// @title EtnaStakingOnBlockStartReleaseSeatsGasTest
/// @notice Every bond of m loses 10% and releases its seat; the measured call clears 256 nonzero
/// snapshot record words.
contract EtnaStakingOnBlockStartReleaseSeatsGasTest is EtnaStakingOnBlockStartGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(2, MISS_RELEASE_LIMIT, MIN_STAKE);
        _blockStart(1, type(uint128).max);
        for (uint8 seat; seat < N_MAX; ++seat) {
            assertEq(staking.missCount(seat), 1, "count 1 after the first call");
        }
    }

    function test_gas_onBlockStart_PenaltiesReleaseEverySeat() external {
        _measure("on_block_start_128_penalties_seats_released", MIN_STAKE);

        for (uint8 seat; seat < N_MAX; ++seat) {
            _assertBondInSeat(seat, false, 0, "seat released");
        }
        for (uint256 offset = 1; offset < 259; ++offset) {
            assertEq(_word(offset), 0, "an empty snapshot");
        }
    }
}

/// @title EtnaStakingOnBlockStartReleaseLimitGasTest
/// @notice Every bond of 2m reaches missLimit and missReleaseLimit (both 2) in the same call,
/// stays above m and releases its seat; the measured call clears 256 nonzero record words.
contract EtnaStakingOnBlockStartReleaseLimitGasTest is EtnaStakingOnBlockStartGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(2, 2, 2 * MIN_STAKE);
        _blockStart(1, type(uint128).max);
        for (uint8 seat; seat < N_MAX; ++seat) {
            assertEq(staking.missCount(seat), 1, "count 1 after the first call");
        }
    }

    function test_gas_onBlockStart_PenaltiesThenReleaseEverySeatAtTheLimit() external {
        _measure("on_block_start_128_penalties_released_at_limit", 2 * MIN_STAKE);

        for (uint8 seat; seat < N_MAX; ++seat) {
            _assertBondInSeat(seat, false, 0, "seat released");
            assertEq(staking.missCount(seat), 0, "the count is discarded");
            IEtnaStaking.Bond memory bond = staking.bondAt(seat);
            assertGe(bond.effStake, MIN_STAKE, "above m after the penalty");
            assertEq(bond.exitHeight, NO_EXIT, "no exit set");
        }
        for (uint256 offset = 1; offset < 259; ++offset) {
            assertEq(_word(offset), 0, "an empty snapshot");
        }
    }
}

string constant REGISTER_GAS = "EtnaStakingRegisterGasTest";
string constant TOP_UP_GAS = "EtnaStakingTopUpGasTest";
string constant REQUEST_EXIT_GAS = "EtnaStakingRequestExitGasTest";
string constant WITHDRAW_GAS = "EtnaStakingWithdrawGasTest";
string constant SLASH_GAS = "EtnaStakingSlashGasTest";
string constant FORFEIT_GAS = "EtnaStakingForfeitGasTest";
string constant SET_MIN_STAKE_GAS = "EtnaStakingSetMinStakeGasTest";
string constant SET_KEY_ALLOWED_GAS = "EtnaStakingSetKeyAllowedGasTest";

/// @title EtnaStakingOperationGasBase
/// @notice Gas snapshots of the staking transactions with cold storage and all 128 seats held
/// by bonds 0 to 127 of m each, all owned by Bob. As on mainnet, a registrar admits validators;
/// it allowed every key the tests use.
/// @dev The measured test is a separate transaction that touches no contract before the call
/// (`cool` would leave the account warm). A snapshot is the frame's gas before refunds, without
/// intrinsic and calldata gas.
abstract contract EtnaStakingOperationGasBase is EtnaStakingTestBase {
    uint8 internal constant LAST_SEAT = 127;

    /// @dev Bond i has key i + 1.
    uint256 internal constant NEW_KEY = 129;
    uint256 internal constant NEXT_KEY = 130;

    address internal constant RECIPIENT = address(0xBEEF);

    bytes32 internal constant INCIDENT = keccak256("incident");

    address internal constant REGISTRAR = address(0x5E57);

    bytes internal registerData;

    function _config() internal view override returns (IEtnaStaking.Config memory cfg_) {
        cfg_ = super._config();
        cfg_.registrar = REGISTRAR;
    }

    function _seatEveryBond(uint256 _missLimit) internal {
        IEtnaStaking.Config memory cfg = _config();
        cfg.missLimit = _missLimit;
        staking = _deploy(cfg);
        for (uint256 pk = 1; pk <= NEXT_KEY; ++pk) {
            _allowKey(pk);
        }
        for (uint256 pk = 1; pk <= N_MAX; ++pk) {
            _register(pk, Bob, MIN_STAKE);
        }
    }

    /// @dev Approves exactly `_amount`, so the measured transfer also spends the allowance.
    function _fundExact(address _staker, uint256 _amount) internal {
        token.mint(_staker, _amount);
        vm.prank(_staker);
        token.approve(address(staking), _amount);
    }

    /// @dev Reads the staking contract, so only setUp builds it.
    function _registerCall(uint256 _pk, address _owner) internal returns (bytes memory) {
        bytes memory pop = EtnaVoteKeys.popSig(_pk, staking, _owner);
        return abi.encodeCall(IEtnaStaking.register, (EtnaTestKeys.publicKey(_pk), MIN_STAKE, pop));
    }

    function _conflictingVotes(uint256 _pk)
        internal
        pure
        returns (IEtnaStaking.Vote memory a_, IEtnaStaking.Vote memory b_)
    {
        bytes memory chainId =
            LibCometVote.chainId(LibCometVote.chainDomain(L1_CHAIN_ID, L2_CHAIN_ID, INBOX, 0));
        a_ = EtnaVoteKeys.signVote(_pk, _precommit(keccak256("block a")), chainId);
        b_ = EtnaVoteKeys.signVote(_pk, _precommit(keccak256("block b")), chainId);
    }

    function _slash(uint256 _bondId) internal {
        (IEtnaStaking.Vote memory a, IEtnaStaking.Vote memory b) = _conflictingVotes(_bondId + 1);
        vm.prank(Bob);
        staking.slashDoubleSign(_bondId, a, b);
    }

    function _forfeit(uint256 _bondId) internal {
        vm.prank(STAKING_OWNER);
        staking.forfeit(_bondId, INCIDENT, block.timestamp);
    }

    function _measure(
        string memory _group,
        string memory _name,
        address _caller,
        bytes memory _data
    )
        internal
    {
        (bool ok,) = _measureCall(_group, _name, _caller, _data);
        assertTrue(ok, _name);
    }

    function _measureRevert(
        string memory _group,
        string memory _name,
        address _caller,
        bytes memory _data,
        bytes4 _error
    )
        internal
    {
        (bool ok, bytes memory returnData) = _measureCall(_group, _name, _caller, _data);
        assertFalse(ok, _name);
        assertEq(returnData, abi.encodeWithSelector(_error), _name);
    }

    function _measureCall(
        string memory _group,
        string memory _name,
        address _caller,
        bytes memory _data
    )
        private
        returns (bool ok_, bytes memory returnData_)
    {
        address target = address(staking);
        vm.prank(_caller);
        (ok_, returnData_) = target.call(_data);
        uint256 gasUsed = vm.snapshotGasLastCall(_group, _name);
        emit log_named_uint(_name, gasUsed);
    }

    function _precommit(bytes32 _blockHash) private pure returns (IEtnaStaking.Vote memory v_) {
        v_.voteType = 2;
        v_.height = 1000;
        v_.round = 3;
        v_.blockHash = abi.encodePacked(_blockHash);
        v_.partsTotal = 1;
        v_.partsHash = abi.encodePacked(keccak256(abi.encode(_blockHash)));
        v_.timestampSeconds = 1_700_000_000;
        v_.timestampNanos = 123;
        v_.signature = new bytes(65);
    }
}

// ---------------------------------------------------------------
// register
// ---------------------------------------------------------------

/// @title EtnaStakingRegisterGasTest
/// @notice Carol registers into seat 127, the last empty seat.
contract EtnaStakingRegisterGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _requestExit(127);
        _fundExact(Carol, MIN_STAKE);
        registerData = _registerCall(NEW_KEY, Carol);
    }

    function test_gas_register_TakesTheLastEmptySeat() external {
        _measure(REGISTER_GAS, "register_takes_last_empty_seat", Carol, registerData);

        _assertSeatOfBond(128, true, LAST_SEAT, "the new bond in seat 127");
        _assertBondInSeat(LAST_SEAT, true, 128, "seat 127 taken");
    }
}

/// @title EtnaStakingRegisterNoEmptySeatGasTest
contract EtnaStakingRegisterNoEmptySeatGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _fundExact(Carol, MIN_STAKE);
        registerData = _registerCall(NEW_KEY, Carol);
    }

    function test_gas_register_RevertWhen_NoEmptySeat() external {
        _measureRevert(
            REGISTER_GAS,
            "register_reverts_no_empty_seat",
            Carol,
            registerData,
            IEtnaStaking.NoEmptySeat.selector
        );

        assertEq(staking.bondCount(), N_MAX, "no bond issued");
        assertEq(token.balanceOf(Carol), MIN_STAKE, "nothing pulled");
    }
}

/// @title EtnaStakingRegisterAfterSeatChangesGasTest
/// @notice David registers into seat 0 after seats 127 and 0 changed hands.
contract EtnaStakingRegisterAfterSeatChangesGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _requestExit(127);
        _register(NEW_KEY, Carol, MIN_STAKE);
        _slash(0);
        _fundExact(David, MIN_STAKE);
        registerData = _registerCall(NEXT_KEY, David);
    }

    function test_gas_register_AfterSeatChanges() external {
        _measure(REGISTER_GAS, "register_after_seats_changed", David, registerData);

        _assertSeatOfBond(129, true, 0, "the new bond in seat 0");
        _assertBondInSeat(LAST_SEAT, true, 128, "seat 127 kept");
    }
}

// ---------------------------------------------------------------
// topUp
// ---------------------------------------------------------------

/// @title EtnaStakingTopUpGasTest
/// @notice Bob tops up bond 127, which a penalty left below m, back into seat 127.
contract EtnaStakingTopUpGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(1);
        _blockStart(1, uint128(1) << LAST_SEAT);
        _assertSeatOfBond(127, false, 0, "bond 127 below m");
        _fundExact(Bob, MIN_STAKE / 10);
    }

    function test_gas_topUp_ReseatsBondBelowMinStake() external {
        bytes memory data = abi.encodeCall(IEtnaStaking.topUp, (127, MIN_STAKE / 10));
        _measure(TOP_UP_GAS, "top_up_reseats_bond_below_min_stake", Bob, data);

        _assertSeatOfBond(127, true, LAST_SEAT, "seat 127 again");
        assertEq(staking.bondAt(127).effStake, MIN_STAKE, "back at m");
    }
}

/// @title EtnaStakingTopUpAfterSeatChangesGasTest
/// @notice As `EtnaStakingTopUpGasTest`, but bond 0's exit freed seat 0, so bond 127 takes it.
contract EtnaStakingTopUpAfterSeatChangesGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(1);
        _blockStart(1, uint128(1) << LAST_SEAT);
        _requestExit(0);
        _fundExact(Bob, MIN_STAKE / 10);
    }

    function test_gas_topUp_AfterSeatChanges() external {
        bytes memory data = abi.encodeCall(IEtnaStaking.topUp, (127, MIN_STAKE / 10));
        _measure(TOP_UP_GAS, "top_up_after_seats_changed", Bob, data);

        _assertSeatOfBond(127, true, 0, "the lowest empty seat");
        _assertBondInSeat(LAST_SEAT, false, 0, "seat 127 stays empty");
    }
}

// ---------------------------------------------------------------
// requestExit
// ---------------------------------------------------------------

/// @title EtnaStakingRequestExitGasTest
contract EtnaStakingRequestExitGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
    }

    function test_gas_requestExit_ReleasesSeat0() external {
        _measure(
            REQUEST_EXIT_GAS,
            "request_exit_releases_seat_0",
            Bob,
            abi.encodeCall(IEtnaStaking.requestExit, (0))
        );
        _assertBondInSeat(0, false, 0, "seat 0 released");
    }

    function test_gas_requestExit_ReleasesSeat127() external {
        _measure(
            REQUEST_EXIT_GAS,
            "request_exit_releases_seat_127",
            Bob,
            abi.encodeCall(IEtnaStaking.requestExit, (127))
        );
        _assertBondInSeat(LAST_SEAT, false, 0, "seat 127 released");
    }
}

/// @title EtnaStakingRequestExitAfterSeatChangesGasTest
/// @notice Carol requests the exit of bond 128, which took seat 0 after bond 0's forfeiture.
contract EtnaStakingRequestExitAfterSeatChangesGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _forfeit(0);
        _register(NEW_KEY, Carol, MIN_STAKE);
    }

    function test_gas_requestExit_AfterSeatChanges() external {
        _measure(
            REQUEST_EXIT_GAS,
            "request_exit_after_seats_changed",
            Carol,
            abi.encodeCall(IEtnaStaking.requestExit, (128))
        );
        _assertBondInSeat(0, false, 0, "seat 0 released");
    }
}

// ---------------------------------------------------------------
// slashDoubleSign
// ---------------------------------------------------------------

/// @title EtnaStakingSlashGasTest
/// @notice The reporter and slashSink hold no token before the slash.
contract EtnaStakingSlashGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
    }

    function test_gas_slashDoubleSign_ReleasesSeat0() external {
        _measureSlash(0, "slash_double_sign_releases_seat_0");
        _assertBondInSeat(0, false, 0, "seat 0 released");
    }

    function test_gas_slashDoubleSign_ReleasesSeat127() external {
        _measureSlash(127, "slash_double_sign_releases_seat_127");
        _assertBondInSeat(LAST_SEAT, false, 0, "seat 127 released");
    }

    function _measureSlash(uint256 _bondId, string memory _name) private {
        (IEtnaStaking.Vote memory a, IEtnaStaking.Vote memory b) = _conflictingVotes(_bondId + 1);
        _measure(
            SLASH_GAS, _name, David, abi.encodeCall(IEtnaStaking.slashDoubleSign, (_bondId, a, b))
        );
        assertEq(staking.bondAt(_bondId).effStake, 0, "all principal taken");
        assertEq(token.balanceOf(David), MIN_STAKE / 10, "the bounty");
    }
}

/// @title EtnaStakingSlashAfterSeatChangesGasTest
/// @notice David reports bond 128, which took seat 127 after bond 127's exit.
contract EtnaStakingSlashAfterSeatChangesGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _requestExit(127);
        _register(NEW_KEY, Carol, MIN_STAKE);
    }

    function test_gas_slashDoubleSign_AfterSeatChanges() external {
        (IEtnaStaking.Vote memory a, IEtnaStaking.Vote memory b) = _conflictingVotes(NEW_KEY);
        _measure(
            SLASH_GAS,
            "slash_double_sign_after_seats_changed",
            David,
            abi.encodeCall(IEtnaStaking.slashDoubleSign, (128, a, b))
        );
        _assertBondInSeat(LAST_SEAT, false, 0, "seat 127 released");
    }
}

// ---------------------------------------------------------------
// forfeit
// ---------------------------------------------------------------

/// @title EtnaStakingForfeitGasTest
/// @notice The snapshot is the owner's call alone, without the L1 leg, the L2 bridge's message
/// processing and the `DelegateController` dispatch.
contract EtnaStakingForfeitGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
    }

    function test_gas_forfeit_ReleasesSeat0() external {
        _measureForfeit(0, "forfeit_releases_seat_0");
        _assertBondInSeat(0, false, 0, "seat 0 released");
    }

    function test_gas_forfeit_ReleasesSeat127() external {
        _measureForfeit(127, "forfeit_releases_seat_127");
        _assertBondInSeat(LAST_SEAT, false, 0, "seat 127 released");
    }

    function _measureForfeit(uint256 _bondId, string memory _name) private {
        _measure(
            FORFEIT_GAS,
            _name,
            STAKING_OWNER,
            abi.encodeCall(IEtnaStaking.forfeit, (_bondId, INCIDENT, block.timestamp))
        );
        assertTrue(staking.forfeited(_bondId), "forfeited");
        assertEq(token.balanceOf(SLASH_SINK), MIN_STAKE / 10, "the penalty");
    }
}

/// @title EtnaStakingForfeitAfterSeatChangesGasTest
/// @notice The staking owner forfeits bond 128, which took seat 127 after bond 127's slash.
contract EtnaStakingForfeitAfterSeatChangesGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _slash(127);
        _register(NEW_KEY, Carol, MIN_STAKE);
    }

    function test_gas_forfeit_AfterSeatChanges() external {
        _measure(
            FORFEIT_GAS,
            "forfeit_after_seats_changed",
            STAKING_OWNER,
            abi.encodeCall(IEtnaStaking.forfeit, (128, INCIDENT, block.timestamp))
        );
        _assertBondInSeat(LAST_SEAT, false, 0, "seat 127 released");
    }
}

// ---------------------------------------------------------------
// setMinStake
// ---------------------------------------------------------------

/// @title EtnaStakingSetMinStakeGasTest
/// @notice The worst case: the staking owner raises minStake to 2m, above every bond, so all 128
/// seats release in one call, each with a nonzero miss count. As for `forfeit`, the snapshot is the
/// owner's call alone.
contract EtnaStakingSetMinStakeGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _blockStart(1, type(uint128).max);
        for (uint8 seat; seat < N_MAX; ++seat) {
            assertEq(staking.missCount(seat), 1, "count 1 after the block-start call");
        }
    }

    function test_gas_setMinStake_ReleasesEverySeat() external {
        _measure(
            SET_MIN_STAKE_GAS,
            "set_min_stake_releases_128_seats",
            STAKING_OWNER,
            abi.encodeCall(IEtnaStaking.setMinStake, (2 * MIN_STAKE))
        );

        for (uint8 seat; seat < N_MAX; ++seat) {
            _assertBondInSeat(seat, false, 0, "seat released");
            assertEq(staking.missCount(seat), 0, "count reset");
        }
    }
}

// ---------------------------------------------------------------
// setKeyAllowed
// ---------------------------------------------------------------

/// @title EtnaStakingSetKeyAllowedGasTest
/// @notice The registrar allows a key never allowed before.
contract EtnaStakingSetKeyAllowedGasTest is EtnaStakingOperationGasBase {
    function test_gas_setKeyAllowed_AllowsANewKey() external {
        address ckAddr = EtnaTestKeys.ckAddr(NEW_KEY);
        _measure(
            SET_KEY_ALLOWED_GAS,
            "set_key_allowed_allows_new_key",
            REGISTRAR,
            abi.encodeCall(IEtnaStaking.setKeyAllowed, (ckAddr, true))
        );
        assertTrue(staking.keyAllowed(ckAddr), "allowed");
    }
}

// ---------------------------------------------------------------
// withdraw
// ---------------------------------------------------------------

/// @title EtnaStakingWithdrawGasTest
/// @notice Bob withdraws bond 0's whole balance, m, to a recipient that holds no token.
contract EtnaStakingWithdrawGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _requestExit(0);
        vm.roll(block.number + WITHDRAWAL_DELAY);
    }

    function test_gas_withdraw_PaysTheWholeBalance() external {
        _measure(
            WITHDRAW_GAS,
            "withdraw_whole_balance",
            Bob,
            abi.encodeCall(IEtnaStaking.withdraw, (0, RECIPIENT))
        );
        assertEq(token.balanceOf(RECIPIENT), MIN_STAKE, "the whole balance");
    }
}

/// @title EtnaStakingWithdrawAfterSeatChangesGasTest
/// @notice Bob withdraws bond 127's remaining 9m / 10 after its forfeiture.
contract EtnaStakingWithdrawAfterSeatChangesGasTest is EtnaStakingOperationGasBase {
    function setUp() public override {
        super.setUp();
        _seatEveryBond(MISS_LIMIT);
        _forfeit(127);
        _register(NEW_KEY, Carol, MIN_STAKE);
        vm.roll(block.number + WITHDRAWAL_DELAY);
    }

    function test_gas_withdraw_AfterSeatChanges() external {
        _measure(
            WITHDRAW_GAS,
            "withdraw_after_seats_changed",
            Bob,
            abi.encodeCall(IEtnaStaking.withdraw, (127, RECIPIENT))
        );
        assertEq(token.balanceOf(RECIPIENT), MIN_STAKE - MIN_STAKE / 10, "the remainder");
        _assertBondInSeat(LAST_SEAT, true, 128, "seat 127 kept");
    }
}
