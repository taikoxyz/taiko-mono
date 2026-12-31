// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { LibEtnaKeys } from "src/layer2/etna/libs/LibEtnaKeys.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @dev Registers a key as the owner of its bond.
contract EtnaBondOwner {
    function register(
        IEtnaStaking _staking,
        bytes calldata _publicKey,
        uint256 _amount
    )
        external
        returns (uint256)
    {
        IERC20(_staking.token()).approve(address(_staking), _amount);
        return _staking.register(_publicKey, _amount);
    }
}

contract EtnaStakingRegisterTest is EtnaStakingTestBase {
    /// @dev K_i is key number i.
    uint256 private constant _K1 = 1;
    uint256 private constant _K2 = 2;
    uint256 private constant _K3 = 3;
    uint256 private constant _K4 = 4;
    uint256 private constant _K5 = 5;

    /// @dev The reference minStake (1,000,000 TAIKO) and seat count.
    uint256 private constant _REF_MIN_STAKE = 1_000_000 ether;
    uint256 private constant _REF_N_MAX = 128;

    /// @dev Bond i of `_fillReference` has key `_FILL_PK + i`; keys above the last are free.
    uint256 private constant _FILL_PK = 1000;

    /// @dev The ERC-1967 implementation slot.
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // ---------------------------------------------------------------
    // register
    // ---------------------------------------------------------------

    function test_register_TakesLowestEmptySeatInTheSameCall() external {
        assertEq(_register(_K1, Bob, MIN_STAKE), 0, "the first bond id");

        _assertSeatOfBond(0, true, 0, "bond 0");
        _assertBondInSeat(0, true, 0, "seat 0");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(_K1)), bytes32(uint256(0x0001)), "key-to-seat");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K1), true, 0, "key of bond 0");
        IEtnaStaking.Bond memory bond = staking.bondAt(0);
        assertTrue(bond.holdsSeat, "record holds the seat");
        assertEq(bond.seat, 0, "record seat");
        assertEq(staking.missCount(0), 0, "miss count");
    }

    function test_register_RecordsOwnerKeyStakeAndNoExit() external {
        uint256 amount = MIN_STAKE * 5 / 2;
        (bytes32 ckHead, bytes8 ckTail) = EtnaTestKeys.fallbackKey(_K1);
        address ckAddr = EtnaTestKeys.ckAddr(_K1);
        _fund(Bob, amount);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K1);
        EtnaVoteKeys.proveRegistration(_K1, staking, Bob);

        vm.expectEmit(address(staking));
        emit IEtnaStaking.Registered(0, Bob, ckAddr, ckHead, ckTail, amount, 0);
        vm.prank(Bob);
        assertEq(staking.register(publicKey, amount), 0, "bond id");

        IEtnaStaking.Bond memory bond = staking.bondAt(0);
        assertEq(bond.owner, Bob, "owner is the caller");
        assertEq(bond.ckHead, ckHead, "head");
        assertEq(bytes32(bond.ckTail), bytes32(ckTail), "tail");
        assertEq(bond.effStake, amount, "effStake");
        assertEq(bond.exitHeight, 2 ** 48 - 1, "no exit set");
        assertEq(token.balanceOf(address(staking)), amount, "stake held");
        assertEq(token.balanceOf(Bob), 0, "stake pulled");
        assertEq(_bondCount(), 1, "bond count");
    }

    function test_register_IdsCountUpFrom0() external {
        assertEq(_register(_K1, Bob, MIN_STAKE), 0, "first");
        assertEq(_register(_K2, Bob, MIN_STAKE), 1, "second");
        assertEq(_register(_K3, Carol, MIN_STAKE), 2, "third");
        assertEq(_bondCount(), 3, "bond count");
        for (uint8 seat; seat < 3; ++seat) {
            _assertBondInSeat(seat, true, seat, "seat of each id");
        }
    }

    function test_register_RevertWhen_AmountBelowMinStake() external {
        _fund(Bob, MIN_STAKE);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K1);
        EtnaVoteKeys.proveRegistration(_K1, staking, Bob);
        bytes4 stakeTooLow = EtnaStaking.StakeTooLow.selector;

        _assertRegisterReverts(Bob, publicKey, MIN_STAKE - 1, stakeTooLow, "min - 1");
        _assertRegisterReverts(Bob, publicKey, 0, stakeTooLow, "zero");
        // The stake is checked before the key and its signature.
        _assertRegisterReverts(Bob, hex"04", MIN_STAKE - 1, stakeTooLow, "checked first");
        assertEq(_bondCount(), 0, "no bond issued");

        vm.prank(Bob);
        assertEq(staking.register(publicKey, MIN_STAKE), 0, "the minimum is enough");
    }

    function test_register_RevertWhen_KeyUsedBefore() external {
        _register(_K1, Bob, MIN_STAKE);
        uint256 bondId = _register(_K2, Carol, MIN_STAKE);
        bytes4 keyAlreadyUsed = EtnaStaking.KeyAlreadyUsed.selector;
        _fund(David, 3 * MIN_STAKE);
        bytes memory k2 = EtnaTestKeys.publicKey(_K2);
        EtnaVoteKeys.proveRegistration(_K2, staking, David);

        _assertRegisterReverts(David, k2, MIN_STAKE, keyAlreadyUsed, "while unwithdrawn");

        _requestExit(bondId);
        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.prank(Carol);
        staking.withdraw(bondId, Carol);
        _assertRegisterReverts(David, k2, MIN_STAKE, keyAlreadyUsed, "after withdrawal");

        // Bond 0's key is registered too: id 0 is not absence.
        EtnaVoteKeys.proveRegistration(_K1, staking, David);
        _assertRegisterReverts(
            David, EtnaTestKeys.publicKey(_K1), MIN_STAKE, keyAlreadyUsed, "bond 0's key"
        );
        assertEq(_bondCount(), 2, "no bond issued");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K2), true, bondId, "the key keeps its bond");
    }

    function test_register_RevertWhen_EverySeatHeld() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.nMax = 4;
        uint256 minStake = 2.5e26;
        staking = _deploy(cfg, minStake);
        for (uint256 pk = _K1; pk <= _K4; ++pk) {
            _register(pk, Bob, minStake);
        }
        _assertBondInSeat(4, false, 0, "seat nMax does not exist");

        _fund(Carol, 2 * minStake);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K5);
        EtnaVoteKeys.proveRegistration(_K5, staking, Carol);
        bytes4 noEmptySeat = EtnaStaking.NoEmptySeat.selector;
        _assertRegisterReverts(Carol, publicKey, minStake, noEmptySeat, "the minimum");
        _assertRegisterReverts(Carol, publicKey, 2 * minStake, noEmptySeat, "above it");
        _assertRegisterReverts(
            Carol, publicKey, minStake - 1, EtnaStaking.StakeTooLow.selector, "stake checked first"
        );
        EtnaVoteKeys.proveRegistration(_K1, staking, Carol);
        _assertRegisterReverts(
            Carol,
            EtnaTestKeys.publicKey(_K1),
            minStake,
            EtnaStaking.KeyAlreadyUsed.selector,
            "key checked first"
        );

        assertEq(_bondCount(), 4, "no bond issued");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K5), false, 0, "key unused");
        for (uint8 seat; seat < 4; ++seat) {
            _assertBondInSeat(seat, true, seat, "seats kept");
        }
        assertEq(token.balanceOf(Carol), 2 * minStake, "nothing pulled");
    }

    function test_register_TakesTheSeatAnExitFreed() external {
        _register(_K1, Bob, MIN_STAKE);
        _register(_K2, Bob, MIN_STAKE);
        _register(_K3, Bob, MIN_STAKE);
        _requestExit(1);
        _assertBondInSeat(1, false, 0, "seat 1 freed");

        assertEq(_register(_K4, Carol, MIN_STAKE), 3, "bond id");
        _assertSeatOfBond(3, true, 1, "the new bond takes seat 1");
        _assertBondInSeat(1, true, 3, "seat 1");
        _assertBondInSeat(0, true, 0, "seat 0 unchanged");
        _assertBondInSeat(2, true, 2, "seat 2 unchanged");
        _assertBondInSeat(3, false, 0, "seat 3 still empty");
        _assertSeatOfBond(1, false, 0, "the exited bond");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(_K4)), bytes32(uint256(0x0101)), "new key");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(_K2)), bytes32(0), "exited key");
    }

    /// @dev Pause stops no entry point.
    function test_register_IgnoresPause() external {
        vm.prank(STAKING_OWNER);
        staking.pause();
        assertTrue(staking.paused(), "paused");

        uint256 bondId = _register(_K1, Bob, MIN_STAKE);
        _assertSeatOfBond(bondId, true, 0, "registered and seated");

        _fund(Bob, 1);
        vm.prank(Bob);
        staking.topUp(bondId, 1);
        _requestExit(bondId);
        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.prank(Bob);
        staking.withdraw(bondId, Bob);
        assertEq(token.balanceOf(Bob), MIN_STAKE + 1, "withdrawn");
    }

    // ---------------------------------------------------------------
    // Every seat held at the reference configuration
    // ---------------------------------------------------------------

    /// @dev 128 * minStake is far below TAIKO's 10^27 supply.
    function test_register_ReferenceMinStakeFillsEverySeat() external {
        _deployReference(MISS_LIMIT, MISS_RELEASE_LIMIT);
        assertLt(_REF_MIN_STAKE * _REF_N_MAX, 1e27, "below the supply");
        for (uint256 i; i < _REF_N_MAX; ++i) {
            assertEq(
                _registerExpectingSeat(_FILL_PK + i, Bob, _REF_MIN_STAKE, uint8(i)), i, "bond id"
            );
        }
        _assertSeatsInOrder(_REF_N_MAX, "seats 0 to 127");
        assertEq(_bondCount(), _REF_N_MAX, "bond count");
        assertEq(token.balanceOf(address(staking)), _REF_N_MAX * _REF_MIN_STAKE, "stake held");
    }

    function test_register_RevertWhen_EverySeatHeldAtReferenceMinStake() external {
        _fillReference(MISS_LIMIT, MISS_RELEASE_LIMIT);
        uint256 amount = 10 * _REF_MIN_STAKE;
        _fund(Carol, amount);
        uint256 pk = _FILL_PK + _REF_N_MAX;

        EtnaVoteKeys.proveRegistration(pk, staking, Carol);
        _assertRegisterReverts(
            Carol,
            EtnaTestKeys.publicKey(pk),
            amount,
            EtnaStaking.NoEmptySeat.selector,
            "ten times minStake"
        );

        assertEq(_bondCount(), _REF_N_MAX, "no bond issued");
        _assertBondForKey(EtnaTestKeys.ckAddr(pk), false, 0, "key unused");
        assertEq(token.balanceOf(Carol), amount, "nothing pulled");
        _assertSeatsInOrder(_REF_N_MAX, "no seated bond moved");
    }

    /// @dev Seats go in call order, whatever the stake.
    function test_register_FreedSeatGoesToTheFirstCallWhateverItsStake() external {
        _fillReference(MISS_LIMIT, MISS_RELEASE_LIMIT);
        _requestExit(7);
        _assertBondInSeat(7, false, 0, "seat 7 freed");

        uint256 first = _FILL_PK + _REF_N_MAX;
        assertEq(
            _registerExpectingSeat(first, Carol, _REF_MIN_STAKE, 7),
            _REF_N_MAX,
            "the first call's bond"
        );
        _assertSeatOfBond(_REF_N_MAX, true, 7, "the first call takes seat 7");

        uint256 later = first + 1;
        uint256 amount = 10 * _REF_MIN_STAKE;
        _fund(David, amount);
        EtnaVoteKeys.proveRegistration(later, staking, David);
        _assertRegisterReverts(
            David,
            EtnaTestKeys.publicKey(later),
            amount,
            EtnaStaking.NoEmptySeat.selector,
            "the later, larger call"
        );

        assertEq(_bondCount(), _REF_N_MAX + 1, "only the first call's bond");
        assertEq(token.balanceOf(David), amount, "nothing pulled");
        _assertSeatOfBond(7, false, 0, "the exited bond");
        for (uint256 seat; seat < _REF_N_MAX; ++seat) {
            _assertBondInSeat(
                uint8(seat), true, seat == 7 ? _REF_N_MAX : seat, "every other seat kept"
            );
        }
    }

    /// @dev missLimit 1, missReleaseLimit 2: the first miss drops B below
    /// minStake and releases it; the second releases A at the limit, still above minStake.
    function test_topUp_RevertWhen_EverySeatHeldAndTheBondWouldTakeOne() external {
        _deployReference(1, 2);
        uint256 a = _register(_FILL_PK, Bob, 2 * _REF_MIN_STAKE);
        uint256 b = _register(_FILL_PK + 1, Carol, _REF_MIN_STAKE);
        for (uint256 i = 2; i < _REF_N_MAX; ++i) {
            _register(_FILL_PK + i, Bob, _REF_MIN_STAKE);
        }
        _blockStart(1, 3);
        _assertSeatOfBond(b, false, 0, "B released below minStake");
        _blockStart(1, 1);
        _assertSeatOfBond(a, false, 0, "A released at the limit");
        assertGe(staking.bondAt(a).effStake, _REF_MIN_STAKE, "A still at or above minStake");
        assertLt(staking.bondAt(b).effStake, _REF_MIN_STAKE, "B below minStake");

        _register(_FILL_PK + _REF_N_MAX, David, _REF_MIN_STAKE);
        _register(_FILL_PK + _REF_N_MAX + 1, David, _REF_MIN_STAKE);
        _assertBondInSeat(0, true, _REF_N_MAX, "seat 0 retaken");
        _assertBondInSeat(1, true, _REF_N_MAX + 1, "seat 1 retaken");

        _assertTopUpFindsNoSeat(a, 1, "A, one base unit");
        uint256 shortfall = _REF_MIN_STAKE - staking.bondAt(b).effStake;
        _assertTopUpFindsNoSeat(b, shortfall, "B, back to minStake");

        _requestExit(_REF_N_MAX);
        _fund(Carol, shortfall);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.TopUpDeposited(b, shortfall);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatTaken(b, 0);
        vm.prank(Carol);
        staking.topUp(b, shortfall);
        assertEq(staking.bondAt(b).effStake, _REF_MIN_STAKE, "B at exactly minStake");
        _assertTopUpFindsNoSeat(a, 1, "A, again with every seat held");
    }

    // ---------------------------------------------------------------
    // Keys and their signatures
    // ---------------------------------------------------------------

    /// @dev A malformed key is rejected before its signature, and nothing is written.
    function test_register_RevertWhen_PublicKeyMalformed() external {
        _fund(Bob, MIN_STAKE);
        bytes4 invalidPublicKey = LibEtnaKeys.InvalidPublicKey.selector;
        _assertRegisterReverts(Bob, new bytes(39), MIN_STAKE, invalidPublicKey, "39 bytes");
        _assertRegisterReverts(Bob, new bytes(40), MIN_STAKE, invalidPublicKey, "the zero key");

        assertEq(_bondCount(), 0, "no bond issued");
        _assertBondInSeat(0, false, 0, "seat 0 empty");
    }

    function test_register_RevertWhen_SignatureIsNotProven() external {
        _fund(Bob, MIN_STAKE);

        EtnaVoteKeys.prove(new bytes[](0));
        _assertRegistrationNotProven("no proof");
        EtnaVoteKeys.proveRegistration(_K1, staking, Carol);
        _assertRegistrationNotProven("another owner");
        EtnaVoteKeys.proveRegistration(_K2, staking, Bob);
        _assertRegistrationNotProven("another key");
        EtnaVoteKeys.proveRegistration(_K1, _deploy(_config()), Bob);
        _assertRegistrationNotProven("another staking contract");
        vm.chainId(L2_CHAIN_ID + 1);
        EtnaVoteKeys.proveRegistration(_K1, staking, Bob);
        vm.chainId(L2_CHAIN_ID);
        _assertRegistrationNotProven("another chain");

        assertEq(_register(_K1, Bob, MIN_STAKE), 0, "the needed proof registers");
    }

    function test_registerMessage_BindsTheChainTheProxyAndTheOwner() external {
        address proxy = 0x1670010000000000000000000000000000010003;
        vm.etch(proxy, address(staking).code);
        vm.store(proxy, _IMPLEMENTATION_SLOT, vm.load(address(staking), _IMPLEMENTATION_SLOT));
        assertEq(block.chainid, 167_001, "chain");
        assertEq(
            EtnaStaking(proxy).registerMessage(0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa),
            hex"e8ec20c62c22fecba2d4243619d62dc4e2ed3f26afbf3a5256dd5a195685fd25cf23e6281a2ff215"
        );
    }

    /// @dev The owner is the caller, not the account that sends the transaction.
    function test_register_AContractRegistersForItself() external {
        EtnaBondOwner owner = new EtnaBondOwner();
        token.mint(address(owner), MIN_STAKE);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K1);

        EtnaVoteKeys.proveRegistration(_K1, staking, Bob);
        vm.expectRevert(LibEtnaKeys.SignatureNotProven.selector);
        vm.prank(Bob, Bob);
        owner.register(staking, publicKey, MIN_STAKE);

        EtnaVoteKeys.proveRegistration(_K1, staking, address(owner));
        vm.prank(Bob, Bob);
        assertEq(owner.register(staking, publicKey, MIN_STAKE), 0, "bond id");
        assertEq(staking.bondAt(0).owner, address(owner), "the contract owns the bond");
        assertEq(token.balanceOf(address(owner)), 0, "stake pulled from the contract");
    }

    /// @dev One transaction frees the seat and takes it again, so no other key can get it.
    function test_register_ReplacesAKeyInOneTransactionWithEverySeatHeld() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.nMax = 2;
        staking = _deploy(cfg);
        _register(_K1, Carol, MIN_STAKE);
        uint256 oldBond = _register(_K2, Bob, MIN_STAKE);
        _blockStart(0, 2);
        assertEq(staking.missCount(1), 1, "the old key missed a signature");

        _fund(Bob, MIN_STAKE);
        bytes memory newKey = EtnaTestKeys.publicKey(_K3);
        EtnaVoteKeys.proveRegistration(_K3, staking, Bob);
        _assertRegisterReverts(
            Bob, newKey, MIN_STAKE, EtnaStaking.NoEmptySeat.selector, "before the exit"
        );
        vm.startPrank(Bob);
        staking.requestExit(oldBond);
        uint256 newBond = staking.register(newKey, MIN_STAKE);
        vm.stopPrank();

        assertEq(newBond, 2, "a new bond id");
        _assertSeatOfBond(newBond, true, 1, "the new key takes the released seat");
        _assertBondInSeat(1, true, newBond, "seat 1");
        assertEq(staking.missCount(1), 0, "the new key starts at count 0");

        IEtnaStaking.Vote memory a;
        a.voteType = 2;
        a.height = 1;
        IEtnaStaking.Vote memory b;
        b.voteType = 2;
        b.height = 1;
        b.partsTotal = 1;
        bytes memory chainId =
            LibCometVote.chainId(LibCometVote.chainDomain(L1_CHAIN_ID, L2_CHAIN_ID, INBOX, 0));
        EtnaVoteKeys.proveVotes(_K2, a, b, chainId);
        staking.slashDoubleSign(oldBond, 0, a, b);
        assertEq(staking.bondAt(oldBond).effStake, 0, "the old key's bond is slashed");
        assertEq(staking.bondAt(newBond).effStake, MIN_STAKE, "the new bond is untouched");
        _assertSeatOfBond(newBond, true, 1, "the new bond keeps the seat");
    }

    function testFuzz_register_AcceptsAnyKey(bytes32 _ckHead, bytes8 _ckTail) external {
        vm.assume(_ckHead != 0 || _ckTail != 0);
        bytes memory publicKey = bytes.concat(_ckHead, _ckTail);
        address ckAddr = address(uint160(uint256(keccak256(publicKey))));
        _fund(Bob, MIN_STAKE);
        bytes[] memory claims = new bytes[](1);
        claims[0] = bytes.concat(
            bytes32(uint256(0x81a3)), hex"2828", publicKey, staking.registerMessage(Bob)
        );
        EtnaVoteKeys.prove(claims);

        vm.prank(Bob);
        uint256 bondId = staking.register(publicKey, MIN_STAKE);
        assertEq(staking.bondAt(bondId).ckHead, _ckHead, "head");
        assertEq(bytes32(staking.bondAt(bondId).ckTail), bytes32(_ckTail), "tail");
        _assertBondForKey(ckAddr, true, bondId, "key used");
        assertEq(_keySeatWord(ckAddr), bytes32(uint256(0x0001)), "key seated");
    }

    // ---------------------------------------------------------------
    // Views and unissued ids
    // ---------------------------------------------------------------

    function test_views_ReturnAbsenceForUnissuedEmptyAndOutOfRange() external {
        for (uint256 pk = _K1; pk <= _K4; ++pk) {
            _register(pk, Bob, MIN_STAKE);
        }

        _assertSeatOfBond(9, false, 0, "unissued bond");
        _assertBondInSeat(4, false, 0, "empty seat");
        _assertBondInSeat(127, false, 0, "the last seat, empty");
        _assertBondInSeat(200, false, 0, "seat above 128");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K5), false, 0, "unused key");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(_K5)), bytes32(0), "unused key's seat word");
        assertEq(staking.missCount(200), 0, "miss count above 128");
        assertFalse(_forfeited(9), "unissued bond's forfeiture flag");

        IEtnaStaking.Bond memory bond = staking.bondAt(9);
        assertEq(bond.owner, address(0), "unissued owner");
        assertEq(bond.ckHead, bytes32(0), "unissued head");
        assertEq(bytes32(bond.ckTail), bytes32(0), "unissued tail");
        assertFalse(bond.holdsSeat, "unissued holdsSeat");
        assertEq(bond.seat, 0, "unissued seat");
        assertEq(bond.exitHeight, 0, "unissued exit");
        assertEq(bond.effStake, 0, "unissued effStake");

        (uint256 height, uint256 totalStake, IEtnaStaking.SeatMember[] memory members) =
            staking.snapshot();
        assertEq(height, 0, "no snapshot height");
        assertEq(totalStake, 0, "no snapshot total");
        assertEq(members.length, 0, "registration writes no snapshot record");
    }

    function test_views_SeatZeroAndBondIdsAreNotAbsence() external {
        _register(_K1, Bob, MIN_STAKE);
        _register(_K2, Bob, MIN_STAKE);
        _register(_K3, Bob, MIN_STAKE);
        _requestExit(0);
        assertEq(_register(_K4, Carol, MIN_STAKE), 3, "bond id");

        _assertBondInSeat(0, true, 3, "seat 0 holds bond 3");
        _assertSeatOfBond(3, true, 0, "bond 3 holds seat 0");
        _assertSeatOfBond(0, false, 0, "bond 0 holds no seat");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K1), true, 0, "bond 0's key");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(_K4)), bytes32(uint256(0x0001)), "seat 0 word");
    }

    /// @dev Default storage at an unissued id would satisfy `withdraw` past the delay; every call
    /// must still revert before writing.
    function test_unissuedIds_RevertWithoutWritesThenRegisterFresh() external {
        vm.roll(WITHDRAWAL_DELAY + 1);
        _assertUnissuedRevertsWithoutWrites(0, "id 0 of an empty contract");

        _register(_K1, Bob, MIN_STAKE);
        _register(_K2, Bob, MIN_STAKE);
        uint256 next = _bondCount();
        _assertUnissuedRevertsWithoutWrites(next, "the next id");
        _assertUnissuedRevertsWithoutWrites(2 ** 200, "2^200");

        uint256 amount = MIN_STAKE + 7;
        uint256 bondId = _register(_K3, Carol, amount);
        assertEq(bondId, next, "the next id is issued");
        IEtnaStaking.Bond memory bond = staking.bondAt(bondId);
        assertEq(bond.owner, Carol, "owner");
        assertEq(bond.effStake, amount, "effStake");
        assertEq(bond.exitHeight, NO_EXIT, "no exit set");
        _assertSeatOfBond(bondId, true, 2, "seated");

        vm.expectRevert(EtnaStaking.ExitNotSet.selector);
        vm.prank(Carol);
        staking.withdraw(bondId, Carol);

        uint256 exitAt = block.number;
        _requestExit(bondId);
        vm.roll(exitAt + WITHDRAWAL_DELAY - 1);
        vm.expectRevert(EtnaStaking.WithdrawalNotReady.selector);
        vm.prank(Carol);
        staking.withdraw(bondId, Carol);

        vm.roll(exitAt + WITHDRAWAL_DELAY);
        vm.prank(Carol);
        staking.withdraw(bondId, Carol);
        assertEq(token.balanceOf(Carol), amount, "paid");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _deployReference(uint256 _missLimit, uint256 _missReleaseLimit) private {
        IEtnaStaking.Config memory cfg = _config();
        cfg.nMax = _REF_N_MAX;
        cfg.missLimit = _missLimit;
        cfg.missReleaseLimit = _missReleaseLimit;
        staking = _deploy(cfg, _REF_MIN_STAKE);
    }

    function _fillReference(uint256 _missLimit, uint256 _missReleaseLimit) private {
        _deployReference(_missLimit, _missReleaseLimit);
        for (uint256 i; i < _REF_N_MAX; ++i) {
            _register(_FILL_PK + i, Bob, _REF_MIN_STAKE);
        }
    }

    function _assertSeatsInOrder(uint256 _n, string memory _label) private view {
        for (uint256 seat; seat < _n; ++seat) {
            _assertBondInSeat(uint8(seat), true, seat, _label);
            _assertSeatOfBond(seat, true, uint8(seat), _label);
        }
    }

    function _assertTopUpFindsNoSeat(
        uint256 _bondId,
        uint256 _amount,
        string memory _label
    )
        private
    {
        address owner = staking.bondAt(_bondId).owner;
        _fund(owner, _amount);
        uint256 effStake = staking.bondAt(_bondId).effStake;
        assertGe(effStake + _amount, staking.minStake(), string.concat(_label, ": would seat"));
        uint256 held = token.balanceOf(address(staking));

        vm.expectRevert(EtnaStaking.NoEmptySeat.selector);
        vm.prank(owner);
        staking.topUp(_bondId, _amount);

        assertEq(staking.bondAt(_bondId).effStake, effStake, string.concat(_label, ": effStake"));
        assertEq(token.balanceOf(address(staking)), held, string.concat(_label, ": no stake"));
        _assertSeatOfBond(_bondId, false, 0, _label);
    }

    function _registerExpectingSeat(
        uint256 _pk,
        address _owner,
        uint256 _amount,
        uint8 _seat
    )
        private
        returns (uint256 bondId_)
    {
        _fund(_owner, _amount);
        (bytes32 ckHead, bytes8 ckTail) = EtnaTestKeys.fallbackKey(_pk);
        bytes memory publicKey = EtnaTestKeys.publicKey(_pk);
        EtnaVoteKeys.proveRegistration(_pk, staking, _owner);
        uint256 next = _bondCount();
        vm.expectEmit(address(staking));
        emit IEtnaStaking.Registered(
            next, _owner, EtnaTestKeys.ckAddr(_pk), ckHead, ckTail, _amount, _seat
        );
        vm.prank(_owner);
        bondId_ = staking.register(publicKey, _amount);
    }

    /// @dev Default storage names the zero address as an unissued bond's owner.
    function _assertUnissuedRevertsWithoutWrites(
        uint256 _bondId,
        string memory _label
    )
        private
    {
        bytes4 notOwner = EtnaStaking.NotBondOwner.selector;
        _assertRevertsWithoutWrites(
            abi.encodeCall(staking.topUp, (_bondId, 1)), notOwner, string.concat(_label, ": topUp")
        );
        _assertRevertsWithoutWrites(
            abi.encodeCall(staking.requestExit, (_bondId)),
            notOwner,
            string.concat(_label, ": requestExit")
        );
        _assertRevertsWithoutWrites(
            abi.encodeCall(staking.withdraw, (_bondId, Alice)),
            EtnaStaking.UnknownBond.selector,
            string.concat(_label, ": withdraw")
        );
    }

    /// @dev Alice calls.
    function _assertRevertsWithoutWrites(
        bytes memory _call,
        bytes4 _error,
        string memory _label
    )
        private
    {
        vm.record();
        vm.prank(Alice);
        (bool ok, bytes memory err) = address(staking).call(_call);
        (, bytes32[] memory writes) = vm.accesses(address(staking));
        assertFalse(ok, _label);
        assertEq(err, abi.encodeWithSelector(_error), _label);
        assertEq(writes.length, 0, string.concat(_label, ": no storage write"));
    }

    /// @dev Bob's registration of K1 fails for want of its proof and leaves no bond.
    function _assertRegistrationNotProven(string memory _label) private {
        _assertRegisterReverts(
            Bob,
            EtnaTestKeys.publicKey(_K1),
            MIN_STAKE,
            LibEtnaKeys.SignatureNotProven.selector,
            _label
        );
        assertEq(_bondCount(), 0, string.concat(_label, ": no bond issued"));
        _assertBondForKey(EtnaTestKeys.ckAddr(_K1), false, 0, _label);
        assertEq(token.balanceOf(Bob), MIN_STAKE, string.concat(_label, ": nothing pulled"));
    }

    function _assertRegisterReverts(
        address _caller,
        bytes memory _publicKey,
        uint256 _amount,
        bytes4 _error,
        string memory _label
    )
        private
    {
        vm.prank(_caller);
        try staking.register(_publicKey, _amount) returns (uint256 bondId) {
            assertTrue(false, string.concat(_label, ": registered bond ", vm.toString(bondId)));
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(_error), _label);
        }
    }
}
