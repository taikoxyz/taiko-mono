// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";
import { EtnaConformanceReader } from "test/shared/etna/EtnaConformanceReader.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";
import { LibEtnaVectors } from "test/shared/etna/LibEtnaVectors.sol";

/// @title EtnaStakingConformanceTest
/// @notice Runs the staking contract on the cases of the Lean model.
/// @dev `miss_bitmap.json` has no test here: the node computes the bitmap, not a contract.
contract EtnaStakingConformanceTest is EtnaStakingTestBase, EtnaConformanceReader {
    /// @dev The private key of the first bond a test registers itself. Bond i has key `_PK + i`.
    uint256 private constant _PK = 0x100;

    string private constant _NO_CALL =
        "the block is invalid, so the EL makes no block-start call and the contract sees no input";
    string private constant _NO_PRIVATE_KEY =
        "nobody knows the private key that register's proof of possession needs";
    string private constant _INVALID_KEY = "register rejects the key";
    string private constant _INVALID_WORD_2 = "the contract writes zero from bit 72 of word 2 up";
    string private constant _ZERO_CALLER =
        "the contract accepts caller 0 here, against STAKE-4.1-40b; no transaction has that sender";

    // ---------------------------------------------------------------
    // The CometBFT chain id
    // ---------------------------------------------------------------

    function test_chainId_DomainIsTheHashOfThePreimage() external {
        _forEachCase(_loadChainId(), ".domains", _runDomainCase);
    }

    function test_chainId_EncodesTheDomain() external {
        _forEachCase(_loadChainId(), ".chainIds", _runChainIdCase);
    }

    // ---------------------------------------------------------------
    // The block-start call
    // ---------------------------------------------------------------

    function test_extraData_CallCountsExactlyTheMissedSeats() external {
        string memory j = _loadConformance("extra_data.json", "etna-current-extra-data-1");
        _skip("empty", _NO_CALL);
        _skip("first-byte-only", _NO_CALL);
        _skip("28-bytes", _NO_CALL);
        _skip("30-bytes", _NO_CALL);
        _skip("trailing-byte", _NO_CALL);
        _skip("first-byte-0x00", _NO_CALL);
        _skip("first-byte-0x63", _NO_CALL);
        _skip("first-byte-0x65", _NO_CALL);
        _skip("first-byte-0xff", _NO_CALL);
        _skip("short-and-wrong-first-byte", _NO_CALL);
        _fillEverySeat();
        _forEachCase(j, ".vectors", _runExtraDataCase);
    }

    // ---------------------------------------------------------------
    // Governance calls
    // ---------------------------------------------------------------

    function test_minStake_UpdatesAndReleasesAsTheModel() external {
        string memory j = _loadConformance("min_stake.json", "etna-current-min-stake-1");
        _seatMinStakeBonds(j);
        _forEachCase(j, ".vectors", _runMinStakeCase);
    }

    function test_keyAllowed_UpdatesAsTheModel() external {
        _skip("disabled", _ZERO_CALLER);
        _forEachCase(
            _loadConformance("key_allowed.json", "etna-current-key-allowed-1"),
            ".vectors",
            _runKeyAllowedCase
        );
    }

    // ---------------------------------------------------------------
    // Snapshot seat records
    // ---------------------------------------------------------------

    function test_snapshotSeats_RecordsHaveTheModelWords() external {
        string memory j = _loadSnapshotSeats();
        _skip("pack-uint64-max-power", _INVALID_KEY);
        _skip("pack-all-fields-max", _INVALID_KEY);
        _skip("word1-only", _INVALID_KEY);
        _skip("word2-only", _INVALID_KEY);
        _skip("word2-bit-72", _INVALID_WORD_2);
        _skip("word2-bit-255", _INVALID_WORD_2);
        _fillEverySeat();
        _blockStart(0, 0);
        _forEachCase(j, ".records", _runRecordCase);
    }

    function test_snapshotSeats_SnapshotHasTheModelWords() external {
        string memory j = _loadSnapshotSeats();
        _skip("gap", _NO_PRIVATE_KEY);
        _skip("all-128-seats", _NO_PRIVATE_KEY);
        _skip("zero-power", _NO_PRIVATE_KEY);
        _skip("duplicate-key", _NO_PRIVATE_KEY);
        _skip("prefix-0", _INVALID_KEY);
        _skip("prefix-4", _INVALID_KEY);
        _skip("ckX-equals-p", _INVALID_KEY);
        _skip("ckX-max", _INVALID_KEY);
        _skip("ckX-off-curve", _INVALID_KEY);
        _skip("word1-only", _INVALID_KEY);
        _skip("word2-only", _INVALID_KEY);
        _skip("one-bad-member", _INVALID_KEY);
        _skip("word2-bit-72", _INVALID_WORD_2);
        _skip("word2-bit-255", _INVALID_WORD_2);
        _fillEverySeat();
        _blockStart(0, 0);
        _forEachCase(j, ".snapshots", _runSnapshotCase);
    }

    // ---------------------------------------------------------------
    // Helpers: cases
    // ---------------------------------------------------------------

    function _runDomainCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
        pure
    {
        bytes32 domain = LibCometVote.chainDomain(
            _uint(_j, _p, "l1ChainId"),
            _uint(_j, _p, "l2ChainId"),
            _address(_j, _p, "inbox"),
            uint48(_uint(_j, _p, "generation"))
        );
        assertEq(domain, keccak256(_bytes(_j, _p, "expect.preimage")), _id);
    }

    function _runChainIdCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
        pure
    {
        assertEq(
            string(LibCometVote.chainId(_bytes32(_j, _p, "chainDomain"))),
            _string(_j, _p, "expect.chainId"),
            _id
        );
    }

    function _runExtraDataCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
    {
        uint48 generation = uint48(_uint(_j, _p, "expect.generation"));
        bytes memory data = _bytes(_j, _p, "expect.onBlockStartCalldata");
        assertEq(
            data,
            abi.encodeCall(
                IEtnaStaking.onBlockStart, (generation, uint128(_uint(_j, _p, "expect.missBitmap")))
            ),
            _id
        );

        vm.roll(block.number + 1);
        vm.prank(SYSTEM_CALLER);
        (bool ok,) = address(staking).call{ gas: BLOCK_START_GAS }(data);

        assertTrue(ok, _id);
        assertEq(_lastGeneration(), generation, _id);
        uint256[] memory missed = vm.parseJsonUintArray(_j, string.concat(_p, "expect.missedSeats"));
        uint256[N_MAX] memory counts;
        for (uint256 i; i < missed.length; ++i) {
            counts[missed[i]] = 1;
        }
        for (uint256 seat; seat < N_MAX; ++seat) {
            assertEq(
                staking.missCount(uint8(seat)),
                counts[seat],
                string.concat(_id, ": seat ", vm.toString(seat))
            );
        }
    }

    function _runMinStakeCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
    {
        bytes memory data = _bytes(_j, _p, "calldata");
        assertEq(data, abi.encodeCall(IEtnaStaking.setMinStake, (_uint(_j, _p, "value"))), _id);

        _callStaking(_j, _p, _id, address(uint160(_uint(_j, _p, "caller"))), data);

        assertEq(staking.minStake(), _uint(_j, _p, "expect.minStake"), _id);
        string memory seats = string.concat(_p, "expect.seats");
        uint256 n = LibEtnaVectors.lengthAt(_j, seats);
        for (uint256 seat; seat < N_MAX; ++seat) {
            string memory at = string.concat(seats, "[", vm.toString(seat), "]");
            bool occupied = seat < n && !LibEtnaVectors.isNullAt(_j, at);
            uint256 bondId = occupied ? LibEtnaVectors.uintAt(_j, at) : 0;
            _assertBondInSeat(uint8(seat), occupied, bondId, _id);
        }
    }

    /// @dev Only a nonzero registrar can set `prior`. A zero one comes with an upgrade, which
    /// keeps every flag.
    function _runKeyAllowedCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
    {
        address registrar = _address(_j, _p, "registrar");
        address ckAddr = _address(_j, _p, "ckAddr");
        bool prior = LibEtnaVectors.boolAt(_j, string.concat(_p, "prior"));
        IEtnaStaking.Config memory cfg = _config();
        cfg.registrar = registrar == address(0) ? Alice : registrar;
        staking = _deploy(cfg);
        if (prior) {
            vm.prank(cfg.registrar);
            staking.setKeyAllowed(ckAddr, true);
        }
        if (registrar == address(0)) _upgradeRegistrar(registrar);
        assertEq(staking.keyAllowed(ckAddr), prior, _id);

        bytes memory data = _bytes(_j, _p, "calldata");
        bool allowed = LibEtnaVectors.boolAt(_j, string.concat(_p, "allowed"));
        assertEq(data, abi.encodeCall(IEtnaStaking.setKeyAllowed, (ckAddr, allowed)), _id);

        _callStaking(_j, _p, _id, _address(_j, _p, "caller"), data);

        assertEq(
            staking.keyAllowed(ckAddr),
            LibEtnaVectors.boolAt(_j, string.concat(_p, "expect.keyAllowed")),
            _id
        );
    }

    /// @dev In the first, a middle and the last seat, the case's bond replaces the stored one; an
    /// empty record leaves the seat vacant.
    function _runRecordCase(string memory _j, string memory _p, string memory _id) private {
        bool empty = LibEtnaVectors.boolAt(_j, string.concat(_p, "expect.empty"));
        uint8[3] memory seats = [0, 64, 127];
        for (uint256 i; i < seats.length; ++i) {
            uint256 entry = vm.snapshotState();
            _requestExit(seats[i]);
            if (!empty) {
                uint256 pk = _privateKey(
                    uint8(_uint(_j, _p, "expect.ckPrefix")), _bytes32(_j, _p, "expect.ckX")
                );
                uint256 bondId = _register(pk, Bob, _uint(_j, _p, "expect.power") * VP_UNIT);
                _assertSeatOfBond(bondId, true, seats[i], _id);
            }
            // A new generation makes the full store due.
            _blockStart(1, 0);
            _assertRecord(seats[i], _bytes32(_j, _p, "word1"), _bytes32(_j, _p, "word2"), _id);
            vm.revertToState(entry);
        }
    }

    /// @dev The contract stores the records of an over-limit power sum too; a node judges it.
    function _runSnapshotCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
    {
        string memory records = string.concat(_p, "records");
        uint256 count = LibEtnaVectors.lengthAt(_j, records);
        bytes32[2][] memory words = new bytes32[2][](N_MAX);
        for (uint256 i; i < count; ++i) {
            uint256[] memory r =
                vm.parseJsonUintArray(_j, string.concat(records, "[", vm.toString(i), "]"));
            (uint256 seat, uint256 word1, uint256 word2) = (r[0], r[1], r[2]);
            words[seat] = [bytes32(word1), bytes32(word2)];
            _requestExit(seat);
            uint256 pk = _privateKey(uint8(word2), bytes32(word1));
            uint256 bondId = _register(pk, Bob, (word2 >> 8) * VP_UNIT);
            _assertSeatOfBond(bondId, true, uint8(seat), _id);
        }
        // Bond s still holds every seat s without a record.
        for (uint256 seat; seat < N_MAX; ++seat) {
            if (words[seat][1] == 0) _requestExit(seat);
        }
        _blockStart(1, 0);
        for (uint256 seat; seat < N_MAX; ++seat) {
            _assertRecord(seat, words[seat][0], words[seat][1], _id);
        }
    }

    // ---------------------------------------------------------------
    // Helpers: vector files
    // ---------------------------------------------------------------

    function _loadChainId() private view returns (string memory) {
        return _loadConformance("chain_id.json", "etna-current-chain-id-1");
    }

    function _loadSnapshotSeats() private view returns (string memory) {
        return _loadConformance("snapshot_seats.json", "etna-current-snapshot-seats-1");
    }

    // ---------------------------------------------------------------
    // Helpers: staking
    // ---------------------------------------------------------------

    /// @dev Bond s takes seat s with the least stake, whose power is 1.
    function _fillEverySeat() private {
        staking = _deploy(_config(), VP_UNIT);
        for (uint256 seat; seat < N_MAX; ++seat) {
            uint256 bondId = _register(_PK + seat, Bob, VP_UNIT);
            _assertSeatOfBond(bondId, true, uint8(seat), "every seat taken");
        }
    }

    /// @dev Deploys the file's parameters and seats its bonds. Bond 0 holds seat 0 until it exits
    /// for bond 4.
    function _seatMinStakeBonds(string memory _j) private {
        IEtnaStaking.Config memory cfg = _config();
        cfg.vpUnit = LibEtnaVectors.uintAt(_j, ".vpUnit");
        uint256 minStake = LibEtnaVectors.uintAt(_j, ".minStake");
        staking = _deploy(cfg, minStake);
        address owner = address(uint160(LibEtnaVectors.uintAt(_j, ".owner")));
        vm.prank(STAKING_OWNER);
        staking.transferOwnership(owner);
        vm.prank(owner);
        staking.acceptOwnership();

        assertEq(LibEtnaVectors.lengthAt(_j, ".seats"), 4, "seats");
        uint256[2][4] memory seats;
        uint256[5] memory stakes;
        stakes[0] = minStake;
        for (uint256 seat; seat < 4; ++seat) {
            uint256[] memory entry =
                vm.parseJsonUintArray(_j, string.concat(".seats[", vm.toString(seat), "]"));
            seats[seat] = [entry[0], entry[1]];
            stakes[entry[0]] = entry[1];
        }
        for (uint256 bondId; bondId < 5; ++bondId) {
            if (bondId == 4) _requestExit(0);
            assertEq(_register(_PK + bondId, Bob, stakes[bondId]), bondId, "bond id");
        }
        for (uint8 seat; seat < 4; ++seat) {
            _assertBondInSeat(seat, true, seats[seat][0], "initial seat");
        }
    }

    /// @dev Calls `staking` and checks the case's `accepted` and exact `events`.
    function _callStaking(
        string memory _j,
        string memory _p,
        string memory _id,
        address _caller,
        bytes memory _data
    )
        private
    {
        vm.recordLogs();
        vm.prank(_caller);
        (bool ok,) = address(staking).call(_data);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            ok,
            LibEtnaVectors.boolAt(_j, string.concat(_p, "expect.accepted")),
            string.concat(_id, ": accepted")
        );
        string memory events = string.concat(_p, "expect.events");
        assertEq(
            logs.length, LibEtnaVectors.lengthAt(_j, events), string.concat(_id, ": event count")
        );
        for (uint256 i; i < logs.length; ++i) {
            (bytes32[] memory topics, bytes memory data) = _expectedLog(_j, _at(events, i));
            assertEq(logs[i].emitter, address(staking), _id);
            assertEq(logs[i].topics, topics, _id);
            assertEq(logs[i].data, data, _id);
        }
    }

    /// @dev The model writes a `SeatReleased` event decoded and every other event raw.
    function _expectedLog(
        string memory _j,
        string memory _e
    )
        private
        pure
        returns (bytes32[] memory topics_, bytes memory data_)
    {
        if (keccak256(bytes(_string(_j, _e, "event"))) != keccak256("SeatReleased")) {
            return (_bytes32Array(_j, _e, "topics"), _bytes(_j, _e, "data"));
        }
        topics_ = new bytes32[](2);
        topics_[0] = IEtnaStaking.SeatReleased.selector;
        topics_[1] = bytes32(_uint(_j, _e, "bondId"));
        data_ = abi.encode(_uint(_j, _e, "seat"));
    }

    /// @dev Record s is at T + 3 + 2s and T + 4 + 2s.
    function _assertRecord(
        uint256 _seat,
        bytes32 _word1,
        bytes32 _word2,
        string memory _id
    )
        private
        view
    {
        uint256 slot = uint256(T) + 3 + 2 * _seat;
        string memory label = string.concat(_id, ": seat ", vm.toString(_seat));
        assertEq(vm.load(address(staking), bytes32(slot)), _word1, string.concat(label, " word 1"));
        assertEq(
            vm.load(address(staking), bytes32(slot + 1)), _word2, string.concat(label, " word 2")
        );
    }

    /// @dev The model's keys with a known private key are G and -G.
    function _privateKey(uint8 _ckPrefix, bytes32 _ckX) private returns (uint256) {
        uint256[2] memory pks = [1, LibEtnaKeys.N - 1];
        for (uint256 i; i < pks.length; ++i) {
            (uint8 ckPrefix, bytes32 ckX) = EtnaTestKeys.fallbackKey(pks[i]);
            if (ckPrefix == _ckPrefix && ckX == _ckX) return pks[i];
        }
        revert("no known private key");
    }
}
