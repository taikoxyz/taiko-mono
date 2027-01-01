// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { EssentialContract, IVersioned, Vm } from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20V1Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @dev Covers what becomes of a forwarded token when the beacon of its forwarder does not name a
/// bridged token implementation: it names an address without code, it does not answer
/// `implementation()`, it is no beacon at all, or it names the forwarder itself. In every case the
/// token stops, instead of doing something else than a token does, its storage is untouched, its
/// owner can still take it elsewhere, and it is as it was once the beacon answers again.
/// @dev The tests named `KnownLimitation` pin what the forwarder does not catch: a beacon that
/// names another forwarder.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderBeaconFailureTests is ForwarderKit {
    // ---------------------------------------------------------------
    // A beacon that names an address without code
    // ---------------------------------------------------------------

    /// @dev A delegatecall to an address without code succeeds without doing anything. A token
    /// that reported that as a transfer would be worse than a token that is down.
    function test_fallback_RevertWhen_BeaconNamesImplementationWithoutCode() public {
        // An account without code, and no address at all.
        address[2] memory implementations = [makeAddr("no code"), address(0)];
        bytes memory invalidImpl = _error(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);

        for (uint256 i; i < implementations.length; ++i) {
            address token = _deployLegacyToken(i);
            assertEq(_bridgeInToken(i), token);
            address legacyImpl = _implementationSlot(token);
            bytes memory state = _state(token);
            BridgedTokenForwarder namingNothing =
                new BridgedTokenForwarder(_beaconNaming(implementations[i]));

            // Nothing stops the move itself: `upgradeTo` runs nothing on the forwarder.
            vm.prank(deployer);
            UUPSUpgradeable(token).upgradeTo(address(namingNothing));
            assertEq(_implementationSlot(token), address(namingNothing));

            // Every call reverts: transfers, approvals, views, mints, pauses.
            TokenCall[] memory calls = _calls(token);
            for (uint256 j; j < calls.length; ++j) {
                _assertReverts(token, calls[j], invalidImpl);
            }
            _assertReverts(
                token, TokenCall(Emma, abi.encodeCall(EssentialContract.impl, ())), invalidImpl
            );
            _assertReverts(
                token,
                TokenCall(
                    Emma,
                    abi.encodeCall(BridgedTokenForwarder.checkBeacon, (namingNothing.beacon()))
                ),
                invalidImpl
            );
            // What the forwarder answers without its beacon still works.
            assertEq(BridgedTokenForwarder(payable(token)).beacon(), namingNothing.beacon());

            // Only the owner of the token gets it out of there.
            _assertReverts(
                token,
                TokenCall(Emma, abi.encodeCall(UUPSUpgradeable.upgradeTo, (legacyImpl))),
                _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
            );
            vm.prank(deployer);
            UUPSUpgradeable(token).upgradeTo(legacyImpl);

            // Nothing happened to the token in between.
            assertEq(_implementationSlot(token), legacyImpl);
            assertEq(_state(token), state);
            _migrateAs(deployer, token, address(forwarder));
            _assertIsForwardedBy(token, forwarder);
            _mintAndBurnThroughVault(token);
        }
    }

    // ---------------------------------------------------------------
    // A beacon that does not answer
    // ---------------------------------------------------------------

    /// @dev `DefaultResolver` stands for a vault implementation that is no beacon: a UUPS logic
    /// contract the vault proxy can be upgraded to and back from, which has no `implementation()`.
    function test_fallback_RevertWhen_VaultStopsAnsweringImplementation() public {
        address staying = _deployForwardedToken(0);
        address leaving = _deployForwardedToken(1);
        address viaBeacon = _bridgeInToken(2);
        address dedicated = _newImpl(9);
        address vault = _vault();
        address vaultImpl = EssentialContract(vault).impl();
        address notBeaconImpl = resolver.impl();
        bytes memory stayingState = _state(staying);
        bytes memory leavingState = _state(leaving);
        bytes memory beaconState = _state(viaBeacon);
        TokenCall[] memory calls = _calls(staying);

        vm.prank(deployer);
        UUPSUpgradeable(vault).upgradeTo(notBeaconImpl);

        // Every call to a forwarded token reverts, as every call to a beacon proxy token of the
        // vault does, without data: the vault had none to give.
        for (uint256 i; i < calls.length; ++i) {
            _assertReverts(staying, calls[i], "");
            _assertReverts(leaving, calls[i], "");
            _assertReverts(viaBeacon, calls[i], "");
        }
        _assertReverts(
            staying, TokenCall(Emma, abi.encodeCall(BridgedTokenForwarder.checkBeacon, (vault))), ""
        );
        assertEq(BridgedTokenForwarder(payable(staying)).beacon(), vault);

        // The owner of a forwarded token takes it to an implementation of its own, which a beacon
        // proxy token has no way to do while its beacon is down. Nobody else does.
        bytes memory upgradeTo = abi.encodeCall(UUPSUpgradeable.upgradeTo, (dedicated));
        _assertReverts(
            leaving,
            TokenCall(Emma, upgradeTo),
            _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );
        _assertSucceeds(leaving, TokenCall(deployer, upgradeTo));
        assertEq(IVersioned(leaving).version(), 9);
        assertEq(_state(leaving), leavingState);
        _assertSucceeds(leaving, _transferCall());
        _assertReverts(staying, _transferCall(), "");
        _assertReverts(viaBeacon, _transferCall(), "");

        // Once the vault answers again, the tokens that stayed are as they were.
        vm.prank(deployer);
        UUPSUpgradeable(vault).upgradeTo(vaultImpl);
        assertEq(_state(staying), stayingState);
        assertEq(_state(viaBeacon), beaconState);
        _assertIsForwardedBy(staying, forwarder);
        _mintAndBurnThroughVault(staying);
        _mintAndBurnThroughVault(viaBeacon);

        // And the one that left comes back.
        vm.prank(deployer);
        UUPSUpgradeable(leaving).upgradeTo(address(forwarder));
        _assertIsForwardedBy(leaving, forwarder);
        _mintAndBurnThroughVault(leaving);
    }

    /// @dev The revert data of the beacon is what the caller of the token gets, from a forwarded
    /// token as from a beacon proxy token.
    function test_fallback_FailsAsBeaconProxyTokenDoesWhenBeaconReverts() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        bytes memory holdings = _holdings(forwarded);
        assertEq(_holdings(viaBeacon), holdings);
        TokenCall[] memory forwardedCalls = _calls(forwarded);
        TokenCall[] memory beaconCalls = _calls(viaBeacon);
        bytes memory beaconDown = _reason("beacon down");

        vm.mockCallRevert(_vault(), abi.encodeCall(IBeacon.implementation, ()), beaconDown);
        for (uint256 i; i < forwardedCalls.length; ++i) {
            _assertReverts(forwarded, forwardedCalls[i], beaconDown);
            _assertSameOutcome(forwarded, forwardedCalls[i], viaBeacon, beaconCalls[i]);
        }
        vm.clearMockedCalls();

        // Nothing happened to either token, and both take the same calls again.
        assertEq(_holdings(forwarded), holdings);
        assertEq(_holdings(viaBeacon), holdings);
        for (uint256 i; i < forwardedCalls.length; ++i) {
            _assertSucceeds(forwarded, forwardedCalls[i]);
            _assertSucceeds(viaBeacon, beaconCalls[i]);
            assertEq(_holdings(forwarded), _holdings(viaBeacon));
        }
    }

    // ---------------------------------------------------------------
    // A move that comes with a call
    // ---------------------------------------------------------------

    /// @dev A move that comes with a call runs that call through the forwarder at once. If the
    /// forwarder cannot run it, the token does not move.
    function test_upgradeToAndCall_RevertWhen_ForwarderCannotRunCall() public {
        address token = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), token);
        address legacyImpl = _implementationSlot(token);
        bytes memory state = _state(token);
        bytes memory paused = abi.encodeCall(EssentialContract.paused, ());
        address namingNothing =
            address(new BridgedTokenForwarder(_beaconNaming(makeAddr("no code"))));
        address notOfBeacon = address(new BridgedTokenForwarder(address(resolver)));
        // A beacon that is made to name its own forwarder once the forwarder exists.
        UpgradeableBeacon ownBeacon = _newBeacon(legacyImpl);
        address namingItself = address(new BridgedTokenForwarder(address(ownBeacon)));
        vm.prank(beaconOwner);
        ownBeacon.upgradeTo(namingItself);

        // The beacon names an address without code: the error of the forwarder reaches the
        // caller.
        _assertReverts(
            token,
            TokenCall(
                deployer, abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (namingNothing, paused))
            ),
            _error(BridgedTokenForwarder.BTF_INVALID_IMPL.selector)
        );

        // The beacon names the forwarder itself: the same.
        _assertReverts(
            token,
            TokenCall(
                deployer, abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (namingItself, paused))
            ),
            _error(BridgedTokenForwarder.BTF_INVALID_IMPL.selector)
        );

        // The beacon is no beacon.
        _assertReverts(
            token,
            TokenCall(
                deployer, abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (notOfBeacon, paused))
            ),
            _reason(DELEGATECALL_FAILED)
        );

        // The beacon names an implementation that does not have the function called.
        _assertReverts(
            token,
            TokenCall(
                deployer,
                abi.encodeCall(
                    UUPSUpgradeable.upgradeToAndCall,
                    (address(forwarder), abi.encodeCall(IVersioned.version, ()))
                )
            ),
            _reason(DELEGATECALL_FAILED)
        );

        assertEq(_implementationSlot(token), legacyImpl);
        assertEq(_state(token), state);
        _mintAndBurnThroughVault(token);
    }

    // ---------------------------------------------------------------
    // A vault that names the forwarder
    // ---------------------------------------------------------------

    /// @dev A vault that names the forwarder of its tokens stops every token it has, the beacon
    /// proxies as well, at once and for little gas. The vault takes it, because the forwarder
    /// answers `proxiableUUID()` as a bridged token implementation does. A forwarder that delegated
    /// to itself would send each call round in a circle until its gas ran out.
    function test_fallback_RevertWhen_VaultNamesForwarderAsImplementation() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        bytes memory state = _state(forwarded);
        bytes memory beaconState = _state(viaBeacon);
        TokenCall[] memory calls = _calls(forwarded);
        TokenCall[] memory beaconCalls = _calls(viaBeacon);

        _upgradeVaultTo(address(forwarder));
        assertEq(IBeacon(_vault()).implementation(), address(forwarder));

        // Transfers, approvals, views, mints, pauses.
        for (uint256 i; i < calls.length; ++i) {
            _assertRefusedCheaply(forwarded, calls[i]);
            _assertRefusedCheaply(viaBeacon, beaconCalls[i]);
        }
        _assertRefusedCheaply(
            forwarded, TokenCall(Emma, abi.encodeCall(EssentialContract.impl, ()))
        );
        // A view as a contract or a node calls it.
        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);
        EssentialContract(forwarded).paused();
        // What the forwarder answers without its beacon still works.
        assertEq(BridgedTokenForwarder(payable(forwarded)).beacon(), _vault());

        // Once the vault names an implementation again, the tokens are as they were.
        _upgradeVaultTo(_newImpl(7));
        assertEq(_state(forwarded), state);
        assertEq(_state(viaBeacon), beaconState);
        assertEq(IVersioned(forwarded).version(), 7);
        _mintAndBurnThroughVault(forwarded);
        _mintAndBurnThroughVault(viaBeacon);
    }

    /// @dev The check before a move tells, on the forwarder and through a token that is behind it
    /// already.
    function test_checkBeacon_RevertWhen_VaultNamesForwarderAsImplementation() public {
        address token = _deployForwardedToken(0);
        address vault = _vault();
        TokenCall memory checkBeacon =
            TokenCall(Emma, abi.encodeCall(BridgedTokenForwarder.checkBeacon, (vault)));
        forwarder.checkBeacon(vault);
        _assertSucceeds(token, checkBeacon);

        _upgradeVaultTo(address(forwarder));

        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);
        forwarder.checkBeacon(vault);
        _assertRefusedCheaply(address(forwarder), checkBeacon);
        _assertRefusedCheaply(token, checkBeacon);

        // A beacon that is not the forwarder's is still turned down for that.
        vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
        forwarder.checkBeacon(_otherVault());
    }

    // ---------------------------------------------------------------
    // A vault that names another forwarder: known limitations
    // ---------------------------------------------------------------

    /// @dev Known limitation: the forwarder tells when its beacon names the forwarder itself, not
    /// when it names another one, which the guard of a vault takes as well. Named the forwarder
    /// of another vault, the vault makes every token it has run the implementation of that other
    /// vault, for which the other vault is the one that mints and burns. `checkBeacon` has
    /// nothing against it.
    function test_fallback_KnownLimitation_FollowsForwarderOfAnotherVaultToItsImplementation()
        public
    {
        address token = _deployForwardedToken(0);
        address otherVault = _otherVault();
        address otherImpl = IBeacon(otherVault).implementation();
        assertTrue(otherImpl != IBeacon(_vault()).implementation());
        BridgedTokenForwarder ofOtherVault = new BridgedTokenForwarder(otherVault);
        TokenCall[] memory calls = _calls(token);
        bytes memory holdings = _holdings(token);
        // What a mint by somebody who is not the vault of the token reverts with.
        (bool minted, bytes memory denied) = _perform(token, TokenCall(Emma, calls[3].data));
        assertFalse(minted);

        _upgradeVaultTo(address(ofOtherVault));
        forwarder.checkBeacon(_vault());

        // A transfer goes through both forwarders to the implementation of the other vault, and
        // happens.
        vm.startStateDiffRecording();
        _assertSucceeds(token, calls[0]);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertEq(_delegatecallsTo(accesses, address(forwarder)), 1);
        assertEq(_delegatecallsTo(accesses, address(ofOtherVault)), 1);
        assertEq(_delegatecallsTo(accesses, otherImpl), 1);
        assertTrue(keccak256(_holdings(token)) != keccak256(holdings), "nothing was transferred");

        // The vault of the token is a stranger to the token now, and the other vault is not.
        _assertReverts(token, calls[3], denied);
        _assertSucceeds(token, TokenCall(otherVault, calls[3].data));
    }

    /// @dev Known limitation: a circle through a second forwarder is not caught. Here the vault
    /// names the forwarder of another beacon, and that beacon names the forwarder of the vault:
    /// neither forwarder is named by its own beacon, both checks pass, and every call to a token
    /// of the vault goes round until the gas passed on runs out, to fail without revert data. It
    /// takes two beacons set wrongly, by the owners of both.
    function test_fallback_KnownLimitation_GoesRoundInCircleThroughForwarderOfAnotherBeacon()
        public
    {
        address staying = _deployForwardedToken(0);
        address leaving = _deployForwardedToken(1);
        address viaBeacon = _bridgeInToken(2);
        bytes memory stayingState = _state(staying);
        bytes memory beaconState = _state(viaBeacon);
        TokenCall[] memory calls = _calls(staying);
        TokenCall[] memory beaconCalls = _calls(viaBeacon);
        UpgradeableBeacon otherBeacon = _newBeacon(address(forwarder));
        BridgedTokenForwarder ofOtherBeacon = new BridgedTokenForwarder(address(otherBeacon));

        _upgradeVaultTo(address(ofOtherBeacon));
        forwarder.checkBeacon(_vault());
        ofOtherBeacon.checkBeacon(address(otherBeacon));

        for (uint256 i; i < calls.length; ++i) {
            _assertRunsOut(staying, calls[i]);
            _assertRunsOut(viaBeacon, beaconCalls[i]);
        }

        // The owner of a forwarded token still takes it elsewhere.
        address dedicated = _newImpl(9);
        vm.prank(deployer);
        UUPSUpgradeable(leaving).upgradeTo(dedicated);
        assertEq(IVersioned(leaving).version(), 9);
        _assertSucceeds(leaving, _transferCall());

        // Once the vault names an implementation again, the tokens that stayed are as they were.
        _upgradeVaultTo(_newImpl(7));
        assertEq(_state(staying), stayingState);
        assertEq(_state(viaBeacon), beaconState);
        assertEq(IVersioned(staying).version(), 7);
        _mintAndBurnThroughVault(staying);
        _mintAndBurnThroughVault(viaBeacon);
    }

    /// @dev Known limitation: where a vault has a second forwarder, the check of the one does not
    /// tell that the vault names the other. Its tokens are stopped all the same, one hop later,
    /// by the forwarder that is named.
    function test_checkBeacon_KnownLimitation_PassesOnAnotherForwarderOfVaultThatNamesForwarder()
        public
    {
        address vault = _vault();
        BridgedTokenForwarder second = new BridgedTokenForwarder(vault);
        address token = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), token);
        _migrateAs(deployer, token, address(second));
        _assertIsForwardedBy(token, second);
        TokenCall[] memory calls = _calls(token);

        _upgradeVaultTo(address(forwarder));

        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);
        forwarder.checkBeacon(vault);
        second.checkBeacon(vault);
        for (uint256 i; i < calls.length; ++i) {
            _assertRefusedCheaply(token, calls[i]);
        }
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Makes `_call` to `_target` with 1,000,000 gas and requires it to revert with
    /// `BTF_INVALID_IMPL` for a small part of that gas: the call did not go round in a circle.
    function _assertRefusedCheaply(address _target, TokenCall memory _call) private {
        vm.prank(_call.caller);
        uint256 gasBefore = gasleft();
        (bool success, bytes memory returnData) = _target.call{ gas: 1_000_000 }(_call.data);
        uint256 gasUsed = gasBefore - gasleft();

        assertFalse(success, "call did not revert");
        assertEq(returnData, _error(BridgedTokenForwarder.BTF_INVALID_IMPL.selector));
        assertLt(gasUsed, 50_000, "the call burnt gas");
    }

    /// @dev Makes `_call` to `_token` with 3,000,000 gas and requires it to fail without data, as
    /// a call that went round in a circle does. Each round passes on 63/64 of the gas it has
    /// left, so the circle ends some five hundred rounds down, where the gas does run out, and
    /// every round gets back what it kept: the call fails for a few hundred thousand gas, many
    /// times what a refusal costs, not for all it was given.
    function _assertRunsOut(address _token, TokenCall memory _call) private {
        vm.prank(_call.caller);
        uint256 gasBefore = gasleft();
        (bool success, bytes memory returnData) = _token.call{ gas: 3_000_000 }(_call.data);
        uint256 gasUsed = gasBefore - gasleft();

        assertFalse(success, "call did not revert");
        assertEq(returnData, "");
        assertGt(gasUsed, 200_000, "the call did not go round in a circle");
    }
}

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC20 at initializer version 1.
contract TestBridgedTokenForwarder_beaconFailure_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderBeaconFailureTests
{ }

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC20 at initializer version 2.
contract TestBridgedTokenForwarder_beaconFailure_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderBeaconFailureTests
{ }

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_beaconFailure_ERC721 is
    ForwarderERC721Kit,
    ForwarderBeaconFailureTests
{ }

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_beaconFailure_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderBeaconFailureTests
{ }
