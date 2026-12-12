// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedERC20,
    BridgedERC20V2,
    BridgedTokenBeaconTestBase,
    EssentialContract,
    IERC20,
    IVersioned,
    Vm
} from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20Kit,
    ForwarderERC20V1Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit
} from "./BridgedTokenForwarder.h.sol";
import {
    Initializable
} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @dev Covers the move of a legacy bridged token, an ERC-1967 proxy over an implementation of its
/// own, to the `BridgedTokenForwarder` of its vault: the owner of the token upgrades it to the
/// forwarder through the UUPS functions of the implementation it runs, with the call its kind uses
/// on mainnet. Nothing but the implementation of the token changes.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderMigrationTests is ForwarderKit {
    function test_upgradeTo_MovesLegacyTokenToForwarder() public {
        address token = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), token);
        address legacyImpl = _implementationSlot(token);
        assertEq(EssentialContract(token).impl(), legacyImpl);
        assertTrue(legacyImpl != IBeacon(_vault()).implementation());
        bytes memory state = _state(token);

        vm.recordLogs();
        vm.record();
        _migrateAs(deployer, token, address(forwarder));

        // The implementation slot is the one slot the move itself writes. A token that has to be
        // initialized further writes the slots of that initializer on top, and nothing else.
        bytes32[] memory extraWrites = _migrationWrites();
        bytes32[] memory expectedWrites = new bytes32[](extraWrites.length + 1);
        expectedWrites[0] = IMPLEMENTATION_SLOT;
        for (uint256 i; i < extraWrites.length; ++i) {
            expectedWrites[i + 1] = extraWrites[i];
        }
        _assertWrittenSlots(token, expectedWrites);
        // The forwarder holds no state before and none after.
        _assertNoStorageWrites(address(forwarder));

        // The token announces its new implementation, and only a token that is initialized
        // further emits anything else.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, extraWrites.length == 0 ? 1 : 2);
        assertEq(logs[0].topics.length, 2);
        assertEq(logs[0].topics[0], IERC1967.Upgraded.selector);
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(address(forwarder)))));
        for (uint256 i; i < logs.length; ++i) {
            assertEq(logs[i].emitter, token);
        }

        // The token is the same ERC-1967 proxy at the same address. Its implementation is the
        // forwarder, and through it the vault, without an ERC-1967 beacon or admin.
        _assertIsForwardedBy(token, forwarder);
        assertEq(BridgedTokenForwarder(payable(token)).beacon(), _vault());

        // Everything it held is still there.
        assertEq(_state(token), state);
        assertEq(_initializedVersion(token), _initializedVersionOnceMigrated());

        // The vault mints and burns it as before, and it now runs what the vault provides.
        _mintAndBurnThroughVault(token);
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(token).version(), 7);
    }

    /// @dev One forwarder serves every legacy token of the vault. Each token keeps what makes it
    /// that token: its holdings and approvals, its owner, a pending transfer of its ownership and
    /// its pause.
    function test_upgradeTo_PreservesStateOfEveryTokenThatMoves() public {
        // A has a pending owner, B is paused and C belongs to somebody else than the vault owner.
        address a = _deployLegacyToken(0);
        address b = _deployLegacyToken(1);
        address c = _deployLegacyToken(2);
        assertEq(_bridgeInToken(0), a);
        assertEq(_bridgeInToken(1), b);
        assertEq(_bridgeInToken(2), c);
        vm.prank(deployer);
        BridgedTokenBase(a).transferOwnership(Frank);
        vm.prank(deployer);
        BridgedTokenBase(b).pause();
        _transferTokenOwnership(c, Emma);

        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);
        bytes memory stateC = _state(c);
        assertEq(BridgedTokenBase(a).pendingOwner(), Frank);
        assertTrue(BridgedTokenBase(b).paused());
        assertEq(BridgedTokenBase(c).owner(), Emma);

        // Each token is moved by its own owner. The vault owner cannot move the token of Emma.
        _migrateAs(deployer, a, address(forwarder));
        _migrateAs(deployer, b, address(forwarder));
        vm.expectRevert(bytes(NOT_OWNER));
        _migrateAs(deployer, c, address(forwarder));
        _migrateAs(Emma, c, address(forwarder));

        _assertIsForwardedBy(a, forwarder);
        _assertIsForwardedBy(b, forwarder);
        _assertIsForwardedBy(c, forwarder);
        assertEq(_state(a), stateA, "state of A");
        assertEq(_state(b), stateB, "state of B");
        assertEq(_state(c), stateC, "state of C");

        // And it is still live state. The pending owner of A can accept.
        vm.prank(Frank);
        BridgedTokenBase(a).acceptOwnership();
        assertEq(BridgedTokenBase(a).owner(), Frank);
        _assertSucceeds(a, _transferCall());

        // B is still paused, until its owner unpauses it.
        _assertReverts(b, _transferCall(), _error(EssentialContract.INVALID_PAUSE_STATUS.selector));
        vm.prank(deployer);
        BridgedTokenBase(b).unpause();
        _assertSucceeds(b, _transferCall());

        // C still obeys its own owner only.
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(c).pause();
        vm.prank(Emma);
        BridgedTokenBase(c).pause();
        assertTrue(BridgedTokenBase(c).paused());
        assertFalse(BridgedTokenBase(a).paused());
    }

    function test_upgradeTo_RevertWhen_CallerIsNotOwnerOfLegacyToken() public {
        // The token has an owner of its own, who is not the owner of the vault, and a pending
        // owner.
        address token = _deployLegacyToken(0);
        _bridgeInToken(0);
        _transferTokenOwnership(token, Emma);
        vm.prank(Emma);
        BridgedTokenBase(token).transferOwnership(Frank);
        address legacyImpl = _implementationSlot(token);
        bytes memory state = _state(token);

        // The vault owner, who also deployed the forwarder, the vault, the bridge, a holder, the
        // pending owner and the forwarder.
        address[6] memory callers =
            [deployer, _vault(), address(tBridge), Alice, Frank, address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(bytes(NOT_OWNER));
            _migrateAs(callers[i], token, address(forwarder));

            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            UUPSUpgradeable(token).upgradeTo(address(forwarder));
        }
        assertEq(_implementationSlot(token), legacyImpl);
        assertEq(_state(token), state);

        // Its owner.
        _migrateAs(Emma, token, address(forwarder));
        _assertIsForwardedBy(token, forwarder);
        assertEq(_state(token), state);
    }

    function testFuzz_upgradeTo_RevertWhen_CallerIsNotOwnerOfLegacyToken(address _caller) public {
        vm.assume(_caller != deployer);
        assumeNotForgeAddress(_caller);
        address token = _deployLegacyToken(0);
        address legacyImpl = _implementationSlot(token);

        vm.expectRevert(bytes(NOT_OWNER));
        _migrateAs(_caller, token, address(forwarder));

        vm.prank(_caller);
        vm.expectRevert(bytes(NOT_OWNER));
        UUPSUpgradeable(token).upgradeTo(address(forwarder));

        assertEq(_implementationSlot(token), legacyImpl);
    }

    /// @dev Pins a pitfall of the move: OpenZeppelin's `upgradeToAndCall` always calls the new
    /// implementation, with empty calldata if it is given none, and the forwarder forwards that
    /// call to an implementation that takes neither empty calldata nor ether. A token moves with
    /// `upgradeTo`, which is the form without a call, or with `upgradeToAndCall` and a call the
    /// implementation answers.
    function test_upgradeToAndCall_RevertWhen_LegacyTokenMovesWithEmptyCall() public {
        address token = _deployLegacyToken(0);
        _bridgeInToken(0);
        address legacyImpl = _implementationSlot(token);
        bytes memory state = _state(token);

        vm.prank(deployer);
        vm.expectRevert(bytes(DELEGATECALL_FAILED));
        UUPSUpgradeable(token).upgradeToAndCall(address(forwarder), "");

        assertEq(_implementationSlot(token), legacyImpl);
        assertEq(EssentialContract(token).impl(), legacyImpl);
        assertEq(_state(token), state);
        _mintAndBurnThroughVault(token);
        state = _state(token);

        // `upgradeTo` runs nothing on the forwarder: the legacy implementation reads its
        // `proxiableUUID()` and writes the slot. The vault is not asked for anything.
        vm.startStateDiffRecording();
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(address(forwarder));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertEq(_delegatecallsTo(accesses, address(forwarder)), 0, "the forwarder ran");
        assertEq(_callsTo(accesses, _vault()), 0, "the vault was called");
        assertEq(_implementationSlot(token), address(forwarder));
        assertEq(_state(token), state);

        // `upgradeToAndCall` with a call that every bridged token answers runs that call through
        // the forwarder, on the implementation of the vault.
        address other = _deployLegacyToken(1);
        _bridgeInToken(1);
        state = _state(other);
        vm.startStateDiffRecording();
        vm.prank(deployer);
        UUPSUpgradeable(other)
            .upgradeToAndCall(address(forwarder), abi.encodeCall(EssentialContract.paused, ()));
        accesses = vm.stopAndReturnStateDiff();
        assertEq(_delegatecallsTo(accesses, address(forwarder)), 1, "the forwarder did not run");
        assertEq(_delegatecallsTo(accesses, IBeacon(_vault()).implementation()), 1);
        assertEq(_implementationSlot(other), address(forwarder));
        assertEq(_state(other), state);
    }

    /// @dev The move is no one-way street: through the forwarder, the owner of the token brings it
    /// back to the implementation it ran before. See `BridgedTokenForwarder_upgradeControl.t.sol`
    /// for everything else the owner can do.
    function test_upgradeTo_OwnerCanMoveTokenBackToLegacyImplementation() public {
        address token = _deployLegacyToken(0);
        _bridgeInToken(0);
        address legacyImpl = _implementationSlot(token);
        _migrateAs(deployer, token, address(forwarder));
        bytes memory state = _state(token);

        vm.expectEmit(token);
        emit IERC1967.Upgraded(legacyImpl);
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(legacyImpl);

        assertEq(_implementationSlot(token), legacyImpl);
        assertEq(EssentialContract(token).impl(), legacyImpl);
        assertEq(_state(token), state);
        _mintAndBurnThroughVault(token);
    }
}

/// @dev `ForwarderMigrationTests` for a legacy ERC20 at initializer version 1, plus what the move
/// means for its EIP-712 domain.
contract TestBridgedTokenForwarder_migration_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderMigrationTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }

    /// @dev The plain `BridgedERC20` has no EIP-712 domain. `init2()`, run as part of the upgrade
    /// to the forwarder, gives the token the domain a `BridgedERC20V2` has from its deployment.
    function test_upgradeToAndCall_GivesV1TokenItsEIP712Domain() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployLegacyToken(0));
        _bridgeInToken(0);
        assertEq(_initializedVersion(address(token)), 1);
        vm.expectRevert();
        token.DOMAIN_SEPARATOR();
        vm.expectRevert();
        token.nonces(Alice);

        vm.expectEmit(address(token));
        emit IERC1967.Upgraded(address(forwarder));
        vm.expectEmit(address(token));
        emit Initializable.Initialized(2);
        _migrateAs(deployer, address(token), address(forwarder));

        // The domain is the name of the token with the version "1", bound to the token itself and
        // not to the forwarder or the implementation.
        assertEq(_initializedVersion(address(token)), 2);
        assertEq(token.DOMAIN_SEPARATOR(), _domainSeparator(address(token), "Token A", "1"));
        (
            ,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,,
        ) = token.eip712Domain();
        assertEq(name, "Token A");
        assertEq(version, "1");
        assertEq(chainId, taikoChainId);
        assertEq(verifyingContract, address(token));
        assertEq(token.nonces(Alice), 0);

        // `init2()` ran once and for all, whoever calls it, and so did `init`.
        address[3] memory callers = [deployer, address(tVault), Emma];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(ALREADY_INITIALIZED));
            token.init2();

            vm.prank(callers[i]);
            vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
            token.init(Emma, address(eTokenC), ethereumChainId, 8, "EMM", "Emma's");
        }
        assertEq(token.owner(), deployer);
        assertEq(token.name(), "Token A");

        // `permit` works on the token.
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, token.DOMAIN_SEPARATOR(), Emma, 40 ether, 0, deadline);
        vm.expectEmit(address(token));
        emit IERC20.Approval(Alice, Emma, 40 ether);
        token.permit(Alice, Emma, 40 ether, deadline, v, r, s);
        assertEq(token.allowance(Alice, Emma), 40 ether);
        assertEq(token.nonces(Alice), 1);
        vm.prank(Emma);
        assertTrue(token.transferFrom(Alice, Emma, 40 ether));
        assertEq(token.balanceOf(Emma), 40 ether);

        // The signature cannot be replayed.
        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        token.permit(Alice, Emma, 40 ether, deadline, v, r, s);
    }

    /// @dev Pins what happens to a version 1 token moved with a plain `upgradeTo`: it follows the
    /// vault at once, but stays at initializer version 1 with an EIP-712 domain that has no name
    /// and no version, until somebody calls the permissionless `init2()`.
    function test_upgradeTo_WithoutInit2LeavesV1TokenWithoutDomainUntilInit2IsCalled() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployLegacyToken(0));
        _bridgeInToken(0);
        bytes memory state = _state(address(token));

        vm.prank(deployer);
        token.upgradeTo(address(forwarder));

        _assertIsForwardedBy(address(token), forwarder);
        assertEq(_state(address(token)), state);
        assertEq(_initializedVersion(address(token)), 1);

        // A permit signed for the token by its name is rejected.
        bytes32 expected = _domainSeparator(address(token), "Token A", "1");
        assertEq(token.DOMAIN_SEPARATOR(), _domainSeparator(address(token), "", ""));
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(AlicePK, expected, Bob, 1 ether, 0, deadline);
        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        token.permit(Alice, Bob, 1 ether, deadline, v, r, s);

        // Anybody can complete the move. It takes nothing but the name the token already has.
        vm.prank(Emma);
        token.init2();
        assertEq(_initializedVersion(address(token)), 2);
        assertEq(token.DOMAIN_SEPARATOR(), expected);
        assertEq(token.owner(), deployer);
        assertEq(_state(address(token)), state);
        token.permit(Alice, Bob, 1 ether, deadline, v, r, s);
        assertEq(token.allowance(Alice, Bob), 1 ether);

        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        token.init2();
    }

    /// @dev `DeployProtocolOnL1` builds the ERC20Vault with the plain `BridgedERC20`. Behind the
    /// forwarder of such a vault there is no `init2()` to call: the mainnet call for a version 1
    /// token reverts. The token moves with a plain `upgradeTo` and keeps running the plain
    /// `BridgedERC20`; once the vault provides `BridgedERC20V2`, `init2()` is still to be called.
    function test_upgradeToAndCall_RevertWhen_VaultProvidesBridgedERC20WithoutInit2() public {
        vm.chainId(taikoChainId);
        address v2Impl = tVault.implementation();
        _upgradeVault(address(new BridgedERC20(address(tVault))));
        BridgedERC20V2 token = BridgedERC20V2(_deployLegacyToken(0));
        _bridgeInToken(0);
        address legacyImpl = _implementationSlot(address(token));
        bytes memory state = _state(address(token));

        vm.expectRevert(bytes(DELEGATECALL_FAILED));
        _migrateAs(deployer, address(token), address(forwarder));
        assertEq(_implementationSlot(address(token)), legacyImpl);
        assertEq(_state(address(token)), state);

        vm.prank(deployer);
        token.upgradeTo(address(forwarder));
        _assertIsForwardedBy(address(token), forwarder);
        assertEq(_state(address(token)), state);
        assertEq(_initializedVersion(address(token)), 1);
        vm.expectRevert();
        token.DOMAIN_SEPARATOR();
        _mintAndBurnThroughVault(address(token));

        // The vault moves on, and the token with it.
        _upgradeVault(v2Impl);
        assertEq(token.DOMAIN_SEPARATOR(), _domainSeparator(address(token), "", ""));
        assertEq(_initializedVersion(address(token)), 1);
        vm.prank(Emma);
        token.init2();
        assertEq(token.DOMAIN_SEPARATOR(), _domainSeparator(address(token), "Token A", "1"));
        assertEq(_initializedVersion(address(token)), 2);
        assertEq(token.balanceOf(Alice), 78 ether);
    }
}

/// @dev `ForwarderMigrationTests` for a legacy ERC20 at initializer version 2, which has an
/// EIP-712 domain and permit nonces before it moves.
contract TestBridgedTokenForwarder_migration_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderMigrationTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }

    /// @dev A version 2 token moves with `upgradeTo`. The call a version 1 token moves with
    /// reverts as a whole, so that a token is never left moved but half initialized.
    function test_upgradeToAndCall_RevertWhen_V2TokenRunsInit2Again() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployLegacyToken(0));
        _bridgeInToken(0);
        address legacyImpl = _implementationSlot(address(token));
        bytes memory state = _state(address(token));
        assertEq(_initializedVersion(address(token)), 2);

        vm.prank(deployer);
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        token.upgradeToAndCall(address(forwarder), abi.encodeCall(BridgedERC20V2.init2, ()));

        assertEq(_implementationSlot(address(token)), legacyImpl);
        assertEq(token.impl(), legacyImpl);
        assertEq(_state(address(token)), state);

        // It moves with the call of its kind.
        _migrateAs(deployer, address(token), address(forwarder));
        _assertIsForwardedBy(address(token), forwarder);
        assertEq(_state(address(token)), state);
    }

    /// @dev The EIP-712 domain and the permit nonces live in the token: a permit signed before the
    /// move is good after it, and a nonce used before the move stays used.
    function test_upgradeTo_PreservesPermitNoncesAndDomainOfV2Token() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployLegacyToken(0));
        _bridgeInToken(0);
        bytes32 separator = token.DOMAIN_SEPARATOR();
        assertEq(separator, _domainSeparator(address(token), "Token A", "1"));
        assertEq(token.nonces(Alice), 1);

        // Alice signs two permits before the token moves, and one of them is used.
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v1, bytes32 r1, bytes32 s1) =
            _signPermit(AlicePK, separator, Emma, 9 ether, 1, deadline);
        (uint8 v2, bytes32 r2, bytes32 s2) =
            _signPermit(AlicePK, separator, Frank, 2 ether, 2, deadline);
        token.permit(Alice, Emma, 9 ether, deadline, v1, r1, s1);

        _migrateAs(deployer, address(token), address(forwarder));

        assertEq(token.DOMAIN_SEPARATOR(), separator);
        assertEq(token.nonces(Alice), 2);
        assertEq(token.allowance(Alice, Emma), 9 ether);

        // The used one cannot be replayed, the other one is still good.
        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        token.permit(Alice, Emma, 9 ether, deadline, v1, r1, s1);
        token.permit(Alice, Frank, 2 ether, deadline, v2, r2, s2);
        assertEq(token.allowance(Alice, Frank), 2 ether);
        assertEq(token.nonces(Alice), 3);
    }
}

/// @dev `ForwarderMigrationTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_migration_ERC721 is ForwarderERC721Kit, ForwarderMigrationTests {
    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderMigrationTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_migration_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderMigrationTests
{
    function setUpOnEthereum()
        internal
        override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase)
    {
        ForwarderERC1155Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnTaiko();
    }
}
