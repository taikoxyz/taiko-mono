// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedTokenBeaconTestBase,
    EssentialContract,
    IVersioned,
    LogicWithForeignProxiableUUID,
    Vm
} from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20Kit,
    ForwarderERC20V1Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import {
    Ownable2StepUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @dev Covers who decides which implementation a forwarded token runs. The vault decides for all
/// of them at once (see `BridgedTokenForwarder_followVault.t.sol`); the owner of a token, and
/// nobody else, can take that one token elsewhere with the `upgradeTo` and `upgradeToAndCall` the
/// forwarder answers, and bring it back. The forwarder knows the owner from storage slot 51 of
/// the token, so the tests on ownership are here as well.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderUpgradeControlTests is ForwarderKit {
    // ---------------------------------------------------------------
    // upgradeTo, upgradeToAndCall: what the owner of a token can do
    // ---------------------------------------------------------------

    function test_upgradeTo_OwnerDetachesForwardedTokenAndReattachesIt() public {
        address token = _deployForwardedToken(0);
        address other = _deployForwardedToken(1);
        address dedicated = _newImpl(9);
        bytes memory state = _state(token);
        bytes32[] memory implementationSlot = new bytes32[](1);
        implementationSlot[0] = IMPLEMENTATION_SLOT;

        // Away from the forwarder, through the `upgradeTo` the forwarder answers. It writes the
        // implementation slot of the token and nothing else.
        vm.record();
        vm.expectEmit(token);
        emit IERC1967.Upgraded(dedicated);
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(dedicated);

        _assertWrittenSlots(token, implementationSlot);
        assertEq(_implementationSlot(token), dedicated);
        assertEq(EssentialContract(token).impl(), dedicated);
        assertEq(IVersioned(token).version(), 9);
        assertEq(_state(token), state);
        _assertReverts(token, TokenCall(Emma, abi.encodeWithSelector(BEACON_SELECTOR)), "");

        // The vault no longer decides for this token. It still mints and burns it.
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(token).version(), 9);
        assertEq(IVersioned(other).version(), 7);
        _mintAndBurnThroughVault(token);
        state = _state(token);

        // Back, through the `upgradeTo` of the dedicated implementation.
        vm.record();
        vm.expectEmit(token);
        emit IERC1967.Upgraded(address(forwarder));
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(address(forwarder));

        _assertWrittenSlots(token, implementationSlot);
        _assertIsForwardedBy(token, forwarder);
        assertEq(IVersioned(token).version(), 7);
        assertEq(_state(token), state);
        _mintAndBurnThroughVault(token);
    }

    function test_upgradeToAndCall_RunsCallOnNewImplementation() public {
        address token = _deployForwardedToken(0);
        address other = _deployForwardedToken(1);
        address dedicated = _newImpl(9);

        // Only the new implementation has `version()`: the call runs there, not on the
        // implementation of the vault, which is not asked for anything.
        vm.expectRevert();
        IVersioned(token).version();
        vm.startStateDiffRecording();
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeToAndCall(dedicated, abi.encodeCall(IVersioned.version, ()));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        assertEq(_delegatecallsTo(accesses, address(forwarder)), 1);
        assertEq(_delegatecallsTo(accesses, dedicated), 1);
        assertEq(_callsTo(accesses, _vault()), 0, "the vault was called");
        assertEq(_implementationSlot(token), dedicated);

        // The call runs on the token and as the caller: here the owner pauses the token in the
        // transaction that moves it.
        vm.expectEmit(other);
        emit IERC1967.Upgraded(dedicated);
        vm.expectEmit(other);
        emit EssentialContract.Paused(deployer);
        vm.prank(deployer);
        UUPSUpgradeable(other)
            .upgradeToAndCall(dedicated, abi.encodeCall(EssentialContract.pause, ()));

        assertEq(_implementationSlot(other), dedicated);
        assertTrue(EssentialContract(other).paused());
    }

    function test_upgradeToAndCall_RevertWhen_NewImplementationRefusesCall() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        bytes memory state = _state(token);

        // A selector the new implementation does not have, and no calldata at all: OpenZeppelin's
        // `upgradeToAndCall` makes the call even then, so it is `upgradeTo` that moves a token
        // without a call.
        bytes[2] memory payloads = [bytes(hex"deadbeef"), bytes("")];
        for (uint256 i; i < payloads.length; ++i) {
            _assertReverts(
                token,
                TokenCall(
                    deployer,
                    abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (dedicated, payloads[i]))
                ),
                _reason(DELEGATECALL_FAILED)
            );
        }

        // The error of a call the new implementation refuses reaches the caller.
        _assertReverts(
            token,
            TokenCall(
                deployer,
                abi.encodeCall(
                    UUPSUpgradeable.upgradeToAndCall,
                    (dedicated, abi.encodeCall(EssentialContract.unpause, ()))
                )
            ),
            _error(EssentialContract.INVALID_PAUSE_STATUS.selector)
        );

        // `upgradeToAndCall` is payable, no function of a bridged token is: ether does not get
        // into a token this way.
        vm.deal(deployer, 1 ether);
        vm.prank(deployer);
        (bool success,) = token.call{
            value: 1 ether
        }(
            abi.encodeCall(
                UUPSUpgradeable.upgradeToAndCall,
                (dedicated, abi.encodeCall(EssentialContract.paused, ()))
            )
        );
        assertFalse(success, "ether taken");
        assertEq(token.balance, 0);
        assertEq(deployer.balance, 1 ether);

        _assertIsForwardedBy(token, forwarder);
        assertEq(_state(token), state);
    }

    function test_upgradeTo_MovesForwardedTokenToForwarderOfAnotherBeacon() public {
        address token = _deployForwardedToken(0);
        address other = _deployForwardedToken(1);
        address twelve = _newImpl(12);
        UpgradeableBeacon otherBeacon = _newBeacon(_newImpl(11));
        BridgedTokenForwarder otherForwarder = new BridgedTokenForwarder(address(otherBeacon));
        bytes memory state = _state(token);

        // The call that comes with the move runs through the new forwarder, on the implementation
        // of its beacon: the implementation of the vault has no `version()`.
        vm.expectEmit(token);
        emit IERC1967.Upgraded(address(otherForwarder));
        vm.prank(deployer);
        UUPSUpgradeable(token)
            .upgradeToAndCall(address(otherForwarder), abi.encodeCall(IVersioned.version, ()));

        _assertIsForwardedBy(token, otherForwarder);
        assertEq(BridgedTokenForwarder(payable(token)).beacon(), address(otherBeacon));
        assertEq(IVersioned(token).version(), 11);
        assertEq(_state(token), state);
        BridgedTokenForwarder(payable(token)).checkBeacon(address(otherBeacon));
        vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
        BridgedTokenForwarder(payable(token)).checkBeacon(_vault());

        // The token follows the other beacon now, not the vault.
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(token).version(), 11);
        assertEq(IVersioned(other).version(), 7);
        vm.prank(beaconOwner);
        otherBeacon.upgradeTo(twelve);
        assertEq(IVersioned(token).version(), 12);
        assertEq(IVersioned(other).version(), 7);
        assertEq(_state(token), state);
        _mintAndBurnThroughVault(token);

        // The owner of the beacon chooses the implementation, not where the token looks for it.
        _assertUpgradeRefused(
            token,
            beaconOwner,
            address(forwarder),
            _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );

        // Back to the forwarder of the vault, through the other forwarder.
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(address(forwarder));
        _assertIsForwardedBy(token, forwarder);
        assertEq(IVersioned(token).version(), 7);
        _mintAndBurnThroughVault(token);
    }

    function test_upgradeTo_WorksWhileForwardedTokenIsPaused() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        vm.prank(deployer);
        BridgedTokenBase(token).pause();

        // A pause stops the token from moving between holders, not between implementations, and
        // it survives the move.
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(dedicated);
        assertEq(IVersioned(token).version(), 9);
        assertTrue(BridgedTokenBase(token).paused());

        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(address(forwarder));
        _assertIsForwardedBy(token, forwarder);
        assertTrue(BridgedTokenBase(token).paused());

        // It opens nothing to anybody else.
        _assertUpgradeRefused(
            token, Emma, dedicated, _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );
    }

    /// @dev The forwarder reads the owner from the token and asks the vault nothing, whether it
    /// grants the upgrade or not: an upgrade does not depend on what becomes of the vault.
    function test_upgradeTo_DoesNotCallBeacon() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        bytes memory upgradeTo = abi.encodeCall(UUPSUpgradeable.upgradeTo, (dedicated));

        vm.startStateDiffRecording();
        _assertReverts(
            token,
            TokenCall(Emma, upgradeTo),
            _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertEq(_delegatecallsTo(accesses, address(forwarder)), 1);
        assertEq(_callsTo(accesses, _vault()), 0, "the vault was called");

        vm.startStateDiffRecording();
        _assertSucceeds(token, TokenCall(deployer, upgradeTo));
        accesses = vm.stopAndReturnStateDiff();
        assertEq(_delegatecallsTo(accesses, address(forwarder)), 1);
        assertEq(_callsTo(accesses, _vault()), 0, "the vault was called");
        assertEq(_implementationSlot(token), dedicated);
    }

    // ---------------------------------------------------------------
    // upgradeTo, upgradeToAndCall: who cannot
    // ---------------------------------------------------------------

    function test_upgradeTo_RevertWhen_CallerIsNotOwnerOfForwardedToken() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        bytes memory denied = _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector);

        // Emma owns the token and has started to hand it over to Frank.
        _transferTokenOwnership(token, Emma);
        vm.prank(Emma);
        BridgedTokenBase(token).transferOwnership(Frank);
        assertEq(BridgedTokenBase(token).pendingOwner(), Frank);

        // A stranger, a holder, the pending owner, the previous owner, who owns the vault, the
        // vault, the bridge, the forwarder, the token itself and the owner of another beacon.
        address[9] memory callers = [
            Carol,
            Alice,
            Frank,
            deployer,
            _vault(),
            address(tBridge),
            address(forwarder),
            token,
            beaconOwner
        ];
        for (uint256 i; i < callers.length; ++i) {
            _assertUpgradeRefused(token, callers[i], dedicated, denied);
            _assertUpgradeRefused(token, callers[i], address(forwarder), denied);
        }

        vm.prank(Emma);
        UUPSUpgradeable(token).upgradeTo(dedicated);
        assertEq(_implementationSlot(token), dedicated);
    }

    function testFuzz_upgradeTo_RevertWhen_CallerIsNotOwnerOfForwardedToken(
        address _caller,
        address _newImplementation,
        bytes memory _data
    )
        public
    {
        vm.assume(_caller != deployer);
        assumeNotForgeAddress(_caller);
        address token = _deployForwardedToken(0);
        bytes memory denied = _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector);

        // Whatever the new implementation and the call: the caller is looked at first.
        _assertReverts(
            token,
            TokenCall(_caller, abi.encodeCall(UUPSUpgradeable.upgradeTo, (_newImplementation))),
            denied
        );
        _assertReverts(
            token,
            TokenCall(
                _caller,
                abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_newImplementation, _data))
            ),
            denied
        );
        assertEq(_implementationSlot(token), address(forwarder));
    }

    function test_upgradeTo_FollowsOwnershipOfForwardedToken() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        bytes memory denied = _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector);

        // A transfer of ownership that was only started changes nothing.
        vm.prank(deployer);
        BridgedTokenBase(token).transferOwnership(Emma);
        assertEq(_ownerSlot(token), deployer);
        _assertUpgradeRefused(token, Emma, dedicated, denied);

        // Once it is accepted, the new owner upgrades and the previous one does not.
        vm.prank(Emma);
        BridgedTokenBase(token).acceptOwnership();
        assertEq(_ownerSlot(token), Emma);
        _assertUpgradeRefused(token, deployer, dedicated, denied);

        vm.prank(Emma);
        UUPSUpgradeable(token).upgradeTo(dedicated);
        assertEq(IVersioned(token).version(), 9);
        assertEq(BridgedTokenBase(token).owner(), Emma);
    }

    function test_upgradeTo_RevertWhen_OwnershipOfForwardedTokenWasRenounced() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        bytes memory denied = _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector);

        vm.prank(deployer);
        BridgedTokenBase(token).renounceOwnership();
        assertEq(BridgedTokenBase(token).owner(), address(0));
        assertEq(vm.load(token, OWNER_SLOT), bytes32(0));

        // Nobody is left to take the token away from the forwarder.
        address[5] memory callers = [deployer, Emma, _vault(), address(forwarder), token];
        for (uint256 i; i < callers.length; ++i) {
            _assertUpgradeRefused(token, callers[i], dedicated, denied);
        }

        // It follows the vault for good.
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(token).version(), 7);
        _mintAndBurnThroughVault(token);
    }

    /// @dev Pins what "nobody" means above. The forwarder compares the caller with the owner slot
    /// as `onlyOwner` of the implementations compares it with `owner()`: on a token without owner,
    /// a call from the zero address passes both. No transaction comes from the zero address.
    function test_upgradeTo_TreatsZeroAddressOnRenouncedTokenAsOnlyOwnerDoes() public {
        address token = _deployForwardedToken(0);
        address dedicated = _newImpl(9);
        vm.prank(deployer);
        BridgedTokenBase(token).renounceOwnership();

        vm.prank(address(0));
        BridgedTokenBase(token).pause();
        assertTrue(BridgedTokenBase(token).paused());

        vm.prank(address(0));
        UUPSUpgradeable(token).upgradeTo(dedicated);
        assertEq(_implementationSlot(token), dedicated);
    }

    function test_upgradeTo_RevertWhen_NewImplementationIsNotUUPSLogic() public {
        address token = _deployForwardedToken(0);
        address other = _deployForwardedToken(1);
        address viaBeacon = _bridgeInToken(2);
        address otherBeacon = address(_newBeacon(_newImpl(9)));
        address foreign = address(new LogicWithForeignProxiableUUID());

        // An address without code answers nothing that could be read as a `proxiableUUID()`.
        _assertUpgradeRefused(token, deployer, makeAddr("no code"), "");
        _assertUpgradeRefused(token, deployer, address(0), "");

        // Contracts that are no UUPS logic: a canonical token, a beacon, and three proxies: the
        // vault, another forwarded token and a beacon proxy token.
        address[5] memory notUUPS = [_canonicalAddress(0), otherBeacon, _vault(), other, viaBeacon];
        for (uint256 i; i < notUUPS.length; ++i) {
            _assertUpgradeRefused(token, deployer, notUUPS[i], _reason(NOT_UUPS));
        }

        // A logic contract of another proxy standard.
        _assertUpgradeRefused(token, deployer, foreign, _reason(UNSUPPORTED_UUID));

        _assertIsForwardedBy(token, forwarder);
    }

    function test_upgradeBeaconTo_RevertWhen_TokenIsForwarded() public {
        address token = _deployForwardedToken(0);
        address otherBeacon = address(_newBeacon(_newImpl(9)));

        // `upgradeBeaconTo` is for beacon proxies. A forwarded token is an ERC-1967 proxy: it has
        // no beacon slot to change, whatever beacon its owner names.
        address[2] memory beacons = [otherBeacon, _vault()];
        for (uint256 i; i < beacons.length; ++i) {
            bytes memory upgradeBeaconTo =
                abi.encodeCall(BridgedTokenBase.upgradeBeaconTo, (beacons[i]));
            _assertReverts(
                token,
                TokenCall(deployer, upgradeBeaconTo),
                _error(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector)
            );
            _assertReverts(token, TokenCall(Emma, upgradeBeaconTo), _reason(NOT_OWNER));
        }

        assertEq(vm.load(token, BEACON_SLOT), bytes32(0));
        _assertIsForwardedBy(token, forwarder);
    }

    /// @dev The forwarder answers `proxiableUUID()` as a UUPS logic contract does, so the
    /// `upgradeBeaconTo` of a beacon proxy token accepts a beacon that names the forwarder. Such a
    /// token reaches the implementation of the vault in two hops and keeps working. The
    /// `upgradeTo` of the forwarder is not for it: its owner gets it back with `upgradeBeaconTo`.
    function test_upgradeTo_RevertWhen_TokenIsBeaconProxyBehindForwarder() public {
        address viaBeacon = _bridgeInToken(0);
        _assertIsBeaconProxyOf(viaBeacon, _vault());
        address namingForwarder = _beaconNaming(address(forwarder));
        address dedicated = _newImpl(9);
        bytes memory upgradeTo = abi.encodeCall(UUPSUpgradeable.upgradeTo, (dedicated));
        bytes memory state = _state(viaBeacon);

        vm.prank(deployer);
        BridgedTokenBase(viaBeacon).upgradeBeaconTo(namingForwarder);
        assertEq(_state(viaBeacon), state);
        assertEq(BridgedTokenForwarder(payable(viaBeacon)).beacon(), _vault());
        _mintAndBurnThroughVault(viaBeacon);

        // Neither the owner nor anybody else.
        _assertReverts(viaBeacon, TokenCall(deployer, upgradeTo), _reason(NOT_ACTIVE_PROXY));
        _assertReverts(viaBeacon, TokenCall(Emma, upgradeTo), _reason(NOT_ACTIVE_PROXY));
        assertEq(vm.load(viaBeacon, IMPLEMENTATION_SLOT), bytes32(0));

        vm.prank(deployer);
        BridgedTokenBase(viaBeacon).upgradeBeaconTo(_vault());
        _assertIsBeaconProxyOf(viaBeacon, _vault());
        _mintAndBurnThroughVault(viaBeacon);
    }

    // ---------------------------------------------------------------
    // The owner of a token
    // ---------------------------------------------------------------

    /// @dev The forwarder relies on OpenZeppelin's `_owner` being the whole of storage slot 51 in
    /// every bridged token: in a legacy token before and after it moves, in a beacon proxy token,
    /// under the implementation the vault names today and under the next one.
    function test_owner_IsStorageSlot51OfEveryBridgedToken() public {
        address legacy = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), legacy);
        address forwarded = _deployForwardedToken(1);
        address viaBeacon = _bridgeInToken(2);
        address[3] memory tokens = [legacy, forwarded, viaBeacon];

        for (uint256 i; i < tokens.length; ++i) {
            BridgedTokenBase token = BridgedTokenBase(tokens[i]);
            assertEq(token.owner(), deployer);
            assertEq(vm.load(tokens[i], OWNER_SLOT), bytes32(uint256(uint160(deployer))));

            // A transfer that was only started leaves the slot alone.
            vm.prank(deployer);
            token.transferOwnership(Emma);
            assertEq(vm.load(tokens[i], OWNER_SLOT), bytes32(uint256(uint160(deployer))));

            vm.prank(Emma);
            token.acceptOwnership();
            assertEq(token.owner(), Emma);
            assertEq(vm.load(tokens[i], OWNER_SLOT), bytes32(uint256(uint160(Emma))));
        }

        // Moving to the forwarder and a new implementation of the vault change nothing about it.
        _migrateAs(Emma, legacy, address(forwarder));
        _upgradeVaultTo(_newImpl(7));
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(IVersioned(tokens[i]).version(), 7);
            assertEq(BridgedTokenBase(tokens[i]).owner(), Emma);
            assertEq(vm.load(tokens[i], OWNER_SLOT), bytes32(uint256(uint160(Emma))));
        }

        // Nor does handing the token on under that implementation.
        _transferTokenOwnership(forwarded, Frank);
        assertEq(vm.load(forwarded, OWNER_SLOT), bytes32(uint256(uint160(Frank))));
        vm.prank(Frank);
        BridgedTokenBase(forwarded).renounceOwnership();
        assertEq(vm.load(forwarded, OWNER_SLOT), bytes32(0));
    }

    function test_transferOwnership_HandsForwardedTokenOverInTwoSteps() public {
        address token = _deployForwardedToken(0);
        BridgedTokenBase ownable = BridgedTokenBase(token);

        vm.expectEmit(token);
        emit Ownable2StepUpgradeable.OwnershipTransferStarted(deployer, Emma);
        vm.prank(deployer);
        ownable.transferOwnership(Emma);
        assertEq(ownable.owner(), deployer);
        assertEq(ownable.pendingOwner(), Emma);

        // Until Emma accepts she owns nothing, and nobody accepts in her place.
        vm.prank(Emma);
        vm.expectRevert(bytes(NOT_OWNER));
        ownable.pause();
        vm.prank(Frank);
        vm.expectRevert("Ownable2Step: caller is not the new owner");
        ownable.acceptOwnership();
        vm.prank(Frank);
        vm.expectRevert(bytes(NOT_OWNER));
        ownable.transferOwnership(Frank);

        vm.expectEmit(token);
        emit OwnableUpgradeable.OwnershipTransferred(deployer, Emma);
        vm.prank(Emma);
        ownable.acceptOwnership();
        assertEq(ownable.owner(), Emma);
        assertEq(ownable.pendingOwner(), address(0));
        assertEq(_ownerSlot(token), Emma);

        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        ownable.pause();
        vm.prank(Emma);
        ownable.pause();
        assertTrue(ownable.paused());
    }

    function test_pause_RevertWhen_CallerIsNotOwnerOfForwardedToken() public {
        address token = _deployForwardedToken(0);
        address other = _deployForwardedToken(1);
        _transferTokenOwnership(token, Emma);

        // The vault owner, the vault, the bridge, a holder and the forwarder.
        address[5] memory callers =
            [deployer, _vault(), address(tBridge), Alice, address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(token).pause();
        }
        assertFalse(BridgedTokenBase(token).paused());

        vm.prank(Emma);
        BridgedTokenBase(token).pause();
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(token).unpause();
        }
        assertTrue(BridgedTokenBase(token).paused());

        // What is paused is the token, not the other token behind the same forwarder.
        assertFalse(BridgedTokenBase(other).paused());
        _assertSucceeds(other, _transferCall());
    }
}

/// @dev `ForwarderUpgradeControlTests` for a legacy ERC20 at initializer version 1.
contract TestBridgedTokenForwarder_upgradeControl_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderUpgradeControlTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderUpgradeControlTests` for a legacy ERC20 at initializer version 2.
contract TestBridgedTokenForwarder_upgradeControl_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderUpgradeControlTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderUpgradeControlTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_upgradeControl_ERC721 is
    ForwarderERC721Kit,
    ForwarderUpgradeControlTests
{
    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderUpgradeControlTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_upgradeControl_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderUpgradeControlTests
{
    function setUpOnEthereum() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnTaiko();
    }
}
