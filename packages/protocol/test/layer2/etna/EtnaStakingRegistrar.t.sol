// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @dev `setUp` deploys a staking proxy whose registrar is `_REGISTRAR`.
contract EtnaStakingRegistrarTest is EtnaStakingTestBase {
    /// @dev K_i is the key of private key i.
    uint256 private constant _K1 = 1;
    uint256 private constant _K2 = 2;

    address private constant _REGISTRAR = address(0x5E57);
    address private constant _NEXT_REGISTRAR = address(0x5E58);

    uint256 private constant _M = MIN_STAKE;

    function setUp() public override {
        super.setUp();
        IEtnaStaking.Config memory cfg = _config();
        cfg.registrar = _REGISTRAR;
        staking = _deploy(cfg);
    }

    // ---------------------------------------------------------------
    // Zero registrar
    // ---------------------------------------------------------------

    function test_register_AnyKeyWhenRegistrarIsZero() external {
        staking = _deploy(_config());
        assertEq(staking.registrar(), address(0), "no registrar");

        _assertSeatOfBond(_register(_K1, Bob, _M), true, 0, "a key nobody allowed takes a seat");
        assertFalse(staking.keyAllowed(EtnaTestKeys.ckAddr(_K1)), "the flag stays unset");
    }

    function test_setKeyAllowed_RevertWhen_RegistrarIsZero() external {
        staking = _deploy(_config());
        address ckAddr = EtnaTestKeys.ckAddr(_K1);
        address[4] memory callers = [STAKING_OWNER, _REGISTRAR, Alice, SYSTEM_CALLER];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(IEtnaStaking.NotRegistrar.selector);
            vm.prank(callers[i]);
            staking.setKeyAllowed(ckAddr, true);
        }
        assertFalse(staking.keyAllowed(ckAddr), "unchanged");
    }

    // ---------------------------------------------------------------
    // setKeyAllowed
    // ---------------------------------------------------------------

    function test_setKeyAllowed_StoresTheFlagAndEmits() external {
        assertEq(staking.registrar(), _REGISTRAR, "registrar");
        address ckAddr = EtnaTestKeys.ckAddr(_K1);

        vm.expectEmit(address(staking));
        emit IEtnaStaking.KeyAllowedSet(ckAddr, true);
        vm.prank(_REGISTRAR);
        staking.setKeyAllowed(ckAddr, true);
        assertTrue(staking.keyAllowed(ckAddr), "allowed");
        assertFalse(staking.keyAllowed(EtnaTestKeys.ckAddr(_K2)), "another key");

        vm.expectEmit(address(staking));
        emit IEtnaStaking.KeyAllowedSet(ckAddr, false);
        vm.prank(_REGISTRAR);
        staking.setKeyAllowed(ckAddr, false);
        assertFalse(staking.keyAllowed(ckAddr), "disallowed");
    }

    function test_setKeyAllowed_RevertWhen_NotRegistrar() external {
        address ckAddr = EtnaTestKeys.ckAddr(_K1);
        address[3] memory callers = [STAKING_OWNER, Alice, SYSTEM_CALLER];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(IEtnaStaking.NotRegistrar.selector);
            vm.prank(callers[i]);
            staking.setKeyAllowed(ckAddr, true);
        }
        assertFalse(staking.keyAllowed(ckAddr), "unchanged");
    }

    /// @dev The bond keeps its seat, sets no exit and can still top up.
    function test_setKeyAllowed_DisallowingKeepsAHeldSeat() external {
        _allowKey(_K1);
        uint256 bondId = _register(_K1, Bob, _M);

        vm.recordLogs();
        vm.prank(_REGISTRAR);
        staking.setKeyAllowed(EtnaTestKeys.ckAddr(_K1), false);
        assertEq(vm.getRecordedLogs().length, 1, "only KeyAllowedSet");
        _assertSeatOfBond(bondId, true, 0, "seat kept");
        assertEq(staking.bondAt(bondId).exitHeight, NO_EXIT, "no exit set");

        _fund(Bob, 1);
        vm.prank(Bob);
        staking.topUp(bondId, 1);
        assertEq(staking.bondAt(bondId).effStake, _M + 1, "topped up");
        _assertSeatOfBond(bondId, true, 0, "still seated");
    }

    // ---------------------------------------------------------------
    // Taking a seat
    // ---------------------------------------------------------------

    function test_register_RevertWhen_KeyNotAllowed() external {
        _allowKey(_K2);
        _fund(Bob, _M);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K1);
        bytes memory pop = EtnaVoteKeys.popSig(_K1, staking, Bob);

        vm.expectRevert(IEtnaStaking.KeyNotAllowed.selector);
        vm.prank(Bob);
        staking.register(publicKey, _M, pop);
        assertEq(staking.bondCount(), 0, "no bond issued");
        _assertBondForKey(EtnaTestKeys.ckAddr(_K1), false, 0, "the key stays unused");
        assertEq(token.balanceOf(Bob), _M, "nothing pulled");
    }

    function test_register_AllowedKeyTakesASeat() external {
        _allowKey(_K1);
        assertEq(_register(_K1, Bob, _M), 0, "bond 0");
        _assertSeatOfBond(0, true, 0, "bond 0 in seat 0");
        _assertBondInSeat(0, true, 0, "seat 0 taken");
    }

    /// @dev A `setMinStake` raise releases the bond. Its top-ups below the new value need no
    /// allowance; the one that reaches it takes a seat only once the key is allowed again.
    function test_topUp_ReseatsOnlyWhileTheKeyIsAllowed() external {
        _allowKey(_K1);
        uint256 bondId = _register(_K1, Bob, _M);
        vm.prank(_REGISTRAR);
        staking.setKeyAllowed(EtnaTestKeys.ckAddr(_K1), false);
        _setMinStake(2 * _M);
        _assertSeatOfBond(bondId, false, 0, "released");

        _fund(Bob, _M);
        vm.prank(Bob);
        staking.topUp(bondId, _M - 1);
        assertEq(staking.bondAt(bondId).effStake, 2 * _M - 1, "below the raised value");

        vm.expectRevert(IEtnaStaking.KeyNotAllowed.selector);
        vm.prank(Bob);
        staking.topUp(bondId, 1);
        assertEq(staking.bondAt(bondId).effStake, 2 * _M - 1, "unchanged");
        _assertSeatOfBond(bondId, false, 0, "still seatless");

        _allowKey(_K1);
        vm.expectEmit(address(staking));
        emit IEtnaStaking.SeatTaken(bondId, 0);
        vm.prank(Bob);
        staking.topUp(bondId, 1);
        _assertSeatOfBond(bondId, true, 0, "seated again");
        assertEq(staking.bondAt(bondId).effStake, 2 * _M, "at the raised value");
    }

    // ---------------------------------------------------------------
    // Replacing the registrar
    // ---------------------------------------------------------------

    /// @dev An upgrade to a new registrar drops every earlier allowance; a held seat stays.
    function test_upgrade_NewRegistrarStartsFromAnEmptyList() external {
        _allowKey(_K1);
        uint256 bondId = _register(_K1, Bob, _M);
        _allowKey(_K2);

        IEtnaStaking.Config memory cfg = _config();
        cfg.registrar = _NEXT_REGISTRAR;
        address next = address(new EtnaStaking(cfg));
        vm.prank(STAKING_OWNER);
        staking.upgradeTo(next);

        assertEq(staking.registrar(), _NEXT_REGISTRAR, "replaced");
        assertFalse(staking.keyAllowed(EtnaTestKeys.ckAddr(_K1)), "K1 no longer allowed");
        assertFalse(staking.keyAllowed(EtnaTestKeys.ckAddr(_K2)), "K2 no longer allowed");
        _assertSeatOfBond(bondId, true, 0, "the seated bond keeps its seat");

        _fund(Carol, _M);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K2);
        bytes memory pop = EtnaVoteKeys.popSig(_K2, staking, Carol);
        vm.expectRevert(IEtnaStaking.KeyNotAllowed.selector);
        vm.prank(Carol);
        staking.register(publicKey, _M, pop);

        vm.expectRevert(IEtnaStaking.NotRegistrar.selector);
        vm.prank(_REGISTRAR);
        staking.setKeyAllowed(EtnaTestKeys.ckAddr(_K2), true);

        _allowKey(_K2);
        vm.prank(Carol);
        assertEq(staking.register(publicKey, _M, pop), 1, "K2 registers once allowed again");
    }

    /// @dev A -> B -> A: returning to an earlier registrar does not bring its allowances back.
    function test_upgrade_ReturningToAnEarlierRegistrarKeepsTheListEmpty() external {
        _allowKey(_K1);
        _upgradeTo(_NEXT_REGISTRAR);
        _upgradeTo(_REGISTRAR);

        assertEq(staking.registrar(), _REGISTRAR, "back to the first registrar");
        assertFalse(staking.keyAllowed(EtnaTestKeys.ckAddr(_K1)), "K1's allowance is gone");
        _fund(Bob, _M);
        bytes memory publicKey = EtnaTestKeys.publicKey(_K1);
        bytes memory pop = EtnaVoteKeys.popSig(_K1, staking, Bob);
        vm.expectRevert(IEtnaStaking.KeyNotAllowed.selector);
        vm.prank(Bob);
        staking.register(publicKey, _M, pop);

        _allowKey(_K1);
        vm.prank(Bob);
        assertEq(staking.register(publicKey, _M, pop), 0, "K1 registers once allowed again");
    }

    /// @dev An upgrade that keeps the registrar keeps its allowances.
    function test_upgrade_SameRegistrarKeepsTheList() external {
        _allowKey(_K1);
        _upgradeTo(_REGISTRAR);

        assertTrue(staking.keyAllowed(EtnaTestKeys.ckAddr(_K1)), "K1 still allowed");
        _assertSeatOfBond(_register(_K1, Bob, _M), true, 0, "K1 takes a seat");
    }

    function _upgradeTo(address _registrar) private {
        IEtnaStaking.Config memory cfg = _config();
        cfg.registrar = _registrar;
        address next = address(new EtnaStaking(cfg));
        vm.prank(STAKING_OWNER);
        staking.upgradeTo(next);
    }
}
