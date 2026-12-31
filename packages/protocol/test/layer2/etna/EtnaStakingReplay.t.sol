// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { TestERC20 } from "test/mocks/TestERC20.sol";
import { EtnaConformanceReader } from "test/shared/etna/EtnaConformanceReader.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @title EtnaStakingReplayTest
/// @notice Replays random runs of the Lean staking ledger on the staking contract, and compares the
/// bonds, the seats, the snapshot, the key records and the token balances after every call.
/// @dev `testdata/etna_current_conformance/README.md` gives the format of a run and lists what the
/// test compares.
contract EtnaStakingReplayTest is EtnaStakingTestBase, EtnaConformanceReader {
    uint256 private constant _KEYS = 9;

    /// @dev Key i of a run is key number `_PK + i`.
    uint256 private constant _PK = 1000;

    uint256 private constant _STAKERS = 5;
    uint256 private constant _PURSE = 2 ** 120;
    uint256 private constant _SINK = 7;
    uint256 private constant _DAO = 8;
    uint256 private constant _LAST_ACCOUNT = 9;

    /// @dev The numbers by which a run names consensus keys and accounts.
    mapping(bytes32 ckHead => mapping(bytes8 ckTail => uint256 key)) private _keyNumbers;
    mapping(address account => uint256 number) private _accountNumbers;

    function test_replay_EveryCallLeavesTheModelState() external {
        for (uint256 i = 1; i <= _KEYS; ++i) {
            (bytes32 ckHead, bytes8 ckTail) = EtnaTestKeys.fallbackKey(_PK + i);
            _keyNumbers[ckHead][ckTail] = i;
        }
        for (uint256 i = 1; i <= _LAST_ACCOUNT; ++i) {
            _accountNumbers[_account(i)] = i;
        }
        _forEachRun("staking_traces.json", "etna-current-staking-traces-1", _replay);
    }

    function _replay(string memory _j, string memory _p, string memory _id) private {
        token = new TestERC20("Bridged Taiko Token", "TAIKO");
        staking = _deploy(_runConfig(_j, _p), _uint(_j, _p, "config.minStake"));
        for (uint256 i = 1; i <= _STAKERS; ++i) {
            _fund(_account(i), _PURSE);
        }
        Reader memory r = Reader(_bytes(_j, _p, "calls"), 0);
        for (uint256 i; r.next < r.data.length; ++i) {
            uint256 mark = _freeMemory();
            vm.roll(_read(r, 4));
            vm.warp(1000 + 2 * block.number);
            uint256 operation = _read(r, 1);
            uint256 caller = _read(r, 1);
            bytes memory data = _callData(r, operation);
            vm.prank(operation == 9 ? SYSTEM_CALLER : _account(caller));
            (bool success,) = address(staking).call(data);

            string memory at =
                string.concat(_id, " call ", vm.toString(i), " operation ", vm.toString(operation));
            assertEq(success ? 1 : 0, _read(r, 1), string.concat(at, ": success"));
            assertEq(_bondsDigest(), _read(r, 4), string.concat(at, ": bonds"));
            assertEq(_seatsDigest(), _read(r, 4), string.concat(at, ": seats"));
            assertEq(_snapshotDigest(), _read(r, 4), string.concat(at, ": snapshot"));
            assertEq(_keysDigest(), _read(r, 4), string.concat(at, ": keys"));
            assertEq(_balancesDigest(), _read(r, 4), string.concat(at, ": balances"));
            _releaseMemory(mark);
        }
    }

    function _runConfig(
        string memory _j,
        string memory _p
    )
        private
        view
        returns (IEtnaStaking.Config memory cfg_)
    {
        cfg_ = _config();
        cfg_.nMax = _uint(_j, _p, "config.nMax");
        cfg_.vpUnit = _uint(_j, _p, "config.vpUnit");
        cfg_.missLimit = _uint(_j, _p, "config.missLimit");
        cfg_.missSlashBps = _uint(_j, _p, "config.missSlashBps");
        cfg_.missReleaseLimit = _uint(_j, _p, "config.missReleaseLimit");
        cfg_.withdrawalDelay = _uint(_j, _p, "config.withdrawalDelay");
        cfg_.slashBountyBps = _uint(_j, _p, "config.slashBountyBps");
        cfg_.slashSink = _account(_SINK);
        cfg_.forfeitBps = _uint(_j, _p, "config.forfeitBps");
        cfg_.registrar = _account(_uint(_j, _p, "config.registrar"));
    }

    // ---------------------------------------------------------------
    // The calls of a run
    // ---------------------------------------------------------------

    function _callData(Reader memory _r, uint256 _operation) private returns (bytes memory) {
        if (_operation == 1) return _registerData(_r);
        if (_operation == 5) return _slashData(_r);
        if (_operation == 7) return abi.encodeCall(staking.setMinStake, (_read(_r, 16)));

        uint256 first = _read(_r, 1);
        if (_operation == 2) return abi.encodeCall(staking.topUp, (first, _read(_r, 16)));
        if (_operation == 3) return abi.encodeCall(staking.requestExit, (first));
        if (_operation == 4) {
            return abi.encodeCall(staking.withdraw, (first, _account(_read(_r, 1))));
        }
        if (_operation == 6) {
            return abi.encodeCall(staking.forfeit, (first, bytes32(uint256(77)), _read(_r, 4)));
        }
        if (_operation == 8) {
            return abi.encodeCall(
                staking.setKeyAllowed, (EtnaTestKeys.ckAddr(_PK + first), _read(_r, 1) == 1)
            );
        }
        assertEq(_operation, 9, "unknown operation");
        return abi.encodeCall(staking.onBlockStart, (uint48(first), uint128(_read(_r, 1))));
    }

    function _registerData(Reader memory _r) private returns (bytes memory) {
        uint256 pk = _PK + _read(_r, 1);
        uint256 amount = _read(_r, 16);
        EtnaVoteKeys.proveRegistration(pk, staking, _account(_read(_r, 1)));
        return abi.encodeCall(staking.register, (EtnaTestKeys.publicKey(pk), amount));
    }

    /// @dev A run names the signer of each vote. The call names the bond of vote A's signer, or an id
    /// that no bond has.
    function _slashData(Reader memory _r) private returns (bytes memory) {
        uint48 generation = uint48(_read(_r, 1));
        bytes memory chainId = LibCometVote.chainId(
            LibCometVote.chainDomain(L1_CHAIN_ID, L2_CHAIN_ID, INBOX, uint48(_read(_r, 1)))
        );
        bytes[] memory claims = new bytes[](2);
        uint256 pkA = _PK + _read(_r, 1);
        IEtnaStaking.Vote memory a = _vote(_r, 5);
        claims[0] = EtnaVoteKeys.voteClaim(pkA, a, chainId);
        uint256 pkB = _PK + _read(_r, 1);
        IEtnaStaking.Vote memory b = _vote(_r, 7);
        claims[1] = EtnaVoteKeys.voteClaim(pkB, b, chainId);
        EtnaVoteKeys.prove(claims);

        (bool registered, uint256 bondId) = staking.bondForKey(EtnaTestKeys.ckAddr(pkA));
        if (!registered) bondId = _bondCount();
        return abi.encodeCall(IEtnaStaking.slashDoubleSign, (bondId, generation, a, b));
    }

    function _vote(
        Reader memory _r,
        uint64 _seconds
    )
        private
        pure
        returns (IEtnaStaking.Vote memory v_)
    {
        v_.voteType = uint8(_read(_r, 1));
        v_.height = uint64(_read(_r, 8));
        v_.round = uint32(_read(_r, 4));
        v_.blockHash = _hash(_read(_r, 1));
        v_.partsTotal = uint32(_read(_r, 1));
        v_.partsHash = _hash(_read(_r, 1));
        v_.timestampSeconds = _seconds;
        v_.timestampNanos = uint32(_seconds + 1);
    }

    // ---------------------------------------------------------------
    // The state of the contract, in the order of the model's words
    // ---------------------------------------------------------------

    function _bondsDigest() private view returns (uint256 digest_) {
        uint256 count = _bondCount();
        digest_ = _add(0, count);
        for (uint256 i; i < count; ++i) {
            IEtnaStaking.Bond memory bond = staking.bondAt(i);
            digest_ = _add(digest_, _accountNumber(bond.owner));
            digest_ = _add(digest_, _keyNumbers[bond.ckHead][bond.ckTail]);
            digest_ = _add(digest_, bond.effStake);
            digest_ = _add(digest_, bond.exitHeight);
            digest_ = _add(digest_, _orZero(bond.holdsSeat, bond.seat));
            digest_ = _add(digest_, _forfeited(i) ? 1 : 0);
        }
    }

    function _seatsDigest() private view returns (uint256 digest_) {
        uint256 nMax = staking.nMax();
        uint256 seats;
        for (uint8 i; i < nMax; ++i) {
            (bool occupied, uint256 bondId) = staking.bondInSeat(i);
            if (occupied) seats |= 1 << i;
            digest_ = _add(digest_, _orZero(occupied, bondId));
            digest_ = _add(digest_, staking.missCount(i));
        }
        assertEq(_occupiedSeats(), seats, "occupied seats");
    }

    function _snapshotDigest() private view returns (uint256 digest_) {
        (uint256 height, uint256 totalStake, IEtnaStaking.SeatMember[] memory members) =
            staking.snapshot();
        digest_ = _add(0, staking.minStake());
        digest_ = _add(digest_, _lastGeneration());
        digest_ = _add(digest_, height);
        digest_ = _add(digest_, _lastFullStoreHeight());
        digest_ = _add(digest_, totalStake);
        for (uint256 i; i < members.length; ++i) {
            digest_ = _add(digest_, members[i].seat);
            digest_ = _add(digest_, _keyNumbers[members[i].ckHead][members[i].ckTail]);
            digest_ = _add(digest_, members[i].power);
        }
        // `snapshot` drops the bits that belong to no field, and one of them makes the candidate
        // unusable (STOR-B-21a).
        for (uint256 seat; seat < 128; ++seat) {
            uint256 packed = uint256(vm.load(address(staking), bytes32(uint256(T) + 4 + 2 * seat)));
            assertEq(packed >> 128, 0, "snapshot record width");
        }
    }

    function _keysDigest() private view returns (uint256 digest_) {
        for (uint256 i = 1; i <= _KEYS; ++i) {
            address ckAddr = EtnaTestKeys.ckAddr(_PK + i);
            (bool registered, uint256 bondId) = staking.bondForKey(ckAddr);
            digest_ = _add(digest_, _orZero(registered, bondId));
            digest_ = _add(digest_, staking.keyAllowed(ckAddr) ? 1 : 0);
            digest_ = _add(digest_, uint256(_keySeatWord(ckAddr)));
        }
    }

    function _balancesDigest() private view returns (uint256 digest_) {
        digest_ = _add(0, token.balanceOf(address(staking)));
        for (uint256 i = 1; i <= _SINK; ++i) {
            digest_ = _add(digest_, token.balanceOf(_account(i)));
        }
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Returns one more than `_value`, or 0 if it is absent. The contract must then return 0 for
    /// it (STAKE-4.1-14d).
    function _orZero(bool _found, uint256 _value) private pure returns (uint256) {
        assertTrue(_found || _value == 0, "absent value");
        return _found ? _value + 1 : 0;
    }

    /// @dev Returns the bitmap of occupied seats, bits 0 to 127 of the word at T + 398.
    function _occupiedSeats() private view returns (uint128) {
        return uint128(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))));
    }

    /// @dev Returns the last height with a full snapshot store, bits 176 to 223 of the word at
    /// T + 398.
    function _lastFullStoreHeight() private view returns (uint48) {
        return uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
    }

    /// @dev Returns the number of `_address`, which is zero or an account of the run.
    function _accountNumber(address _address) private view returns (uint256 number_) {
        number_ = _accountNumbers[_address];
        assertTrue(number_ != 0 || _address == address(0), "unknown account");
    }

    function _account(uint256 _number) private pure returns (address) {
        if (_number == 0) return address(0);
        if (_number == _DAO) return STAKING_OWNER;
        return address(uint160(0x100000 + _number));
    }

    /// @dev Returns the hash that a run gives as one more than its value, with 0 for no hash.
    function _hash(uint256 _word) private pure returns (bytes memory) {
        return _word == 0 ? bytes("") : abi.encode(_word - 1);
    }
}
