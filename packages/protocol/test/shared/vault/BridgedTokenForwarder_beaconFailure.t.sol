// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedTokenBeaconTestBase,
    EssentialContract,
    IVersioned,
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
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { BaseVault } from "src/shared/vault/BaseVault.sol";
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

    /// @dev Pins the one case in which a forwarded token and a beacon proxy token of the same
    /// vault part ways: OpenZeppelin's `BeaconProxy` delegates to whatever its beacon names, an
    /// address without code included, and the call then succeeds without doing anything. The
    /// forwarder refuses. No vault names such an address, so the vault is made to with a mock.
    function test_fallback_RefusesImplementationWithoutCodeThatBeaconProxyTokenRuns() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        bytes memory holdings = _holdings(forwarded);
        assertEq(_holdings(viaBeacon), holdings);
        TokenCall memory transfer = _transferCall();

        vm.mockCall(
            _vault(), abi.encodeCall(IBeacon.implementation, ()), abi.encode(makeAddr("no code"))
        );
        _assertReverts(forwarded, transfer, _error(BridgedTokenForwarder.BTF_INVALID_IMPL.selector));
        (bool success, bytes memory returnData) = _perform(viaBeacon, transfer);
        assertTrue(success, "the beacon proxy token reverted");
        assertEq(returnData, "");
        vm.clearMockedCalls();

        // Neither transfer happened.
        assertEq(_holdings(forwarded), holdings);
        assertEq(_holdings(viaBeacon), holdings);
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
    // A forwarder whose beacon is no beacon
    // ---------------------------------------------------------------

    function test_fallback_RevertWhen_ForwarderIsBoundToContractThatIsNotBeacon() public {
        address token = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), token);
        address legacyImpl = _implementationSlot(token);
        bytes memory state = _state(token);
        BridgedTokenForwarder notOfBeacon = new BridgedTokenForwarder(address(resolver));
        TokenCall memory checkBeacon = TokenCall(
            deployer, abi.encodeCall(BridgedTokenForwarder.checkBeacon, (address(resolver)))
        );

        // `checkBeacon` tells before the move. The move itself does not: `upgradeTo` runs nothing
        // on the forwarder.
        _assertReverts(address(notOfBeacon), checkBeacon, "");
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(address(notOfBeacon));
        assertEq(_implementationSlot(token), address(notOfBeacon));

        TokenCall[] memory calls = _calls(token);
        for (uint256 i; i < calls.length; ++i) {
            _assertReverts(token, calls[i], "");
        }
        _assertReverts(token, checkBeacon, "");
        assertEq(BridgedTokenForwarder(payable(token)).beacon(), address(resolver));

        // Only the owner of the token gets it out of there.
        _assertReverts(
            token,
            TokenCall(Emma, abi.encodeCall(UUPSUpgradeable.upgradeTo, (legacyImpl))),
            _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );
        vm.prank(deployer);
        UUPSUpgradeable(token).upgradeTo(legacyImpl);

        assertEq(_state(token), state);
        _migrateAs(deployer, token, address(forwarder));
        _assertIsForwardedBy(token, forwarder);
        _mintAndBurnThroughVault(token);
    }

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

    /// @dev Why the forwarder has to look out for itself: the guard of a vault takes for a bridged
    /// token implementation any contract that answers `proxiableUUID()` when called directly, and
    /// the forwarder answers it, as it has to for a token to be able to move to it. The vault
    /// implementations built here are the real ones.
    function test_vaultConstructor_AcceptsForwarderAsBridgedTokenImplementation() public {
        address token = _deployForwardedToken(0);
        address vault = _vault();

        // The guard is there: it turns down an address without code and a proxy, a token behind
        // the forwarder included.
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        _newVaultImpl(makeAddr("no code"));
        vm.expectRevert(bytes(MUST_NOT_DELEGATE));
        _newVaultImpl(token);

        // It takes the forwarder.
        address vaultImpl = _newVaultImpl(address(forwarder));
        assertEq(IBeacon(vaultImpl).implementation(), address(forwarder));

        // And nothing keeps the owner of the vault from upgrading the vault to it.
        vm.prank(deployer);
        UUPSUpgradeable(vault).upgradeTo(vaultImpl);
        assertEq(EssentialContract(vault).impl(), vaultImpl);
        assertEq(IBeacon(vault).implementation(), address(forwarder));
    }

    /// @dev A vault that names the forwarder of its tokens stops every token it has, the beacon
    /// proxies as well, at once and for little gas. A forwarder that delegated to itself would
    /// send each call round in a circle until its gas ran out.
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

    /// @dev The way out of a forwarder does not ask the beacon, so it is open while the beacon
    /// names the forwarder: the owner of a token gives it an implementation of its own, and the
    /// token works again.
    function test_upgradeTo_LeavesForwarderThatVaultNamesAsImplementation() public {
        address leaving = _deployForwardedToken(0);
        address staying = _deployForwardedToken(1);
        address dedicated = _newImpl(9);
        bytes memory leavingState = _state(leaving);
        bytes memory stayingState = _state(staying);
        TokenCall[] memory calls = _calls(leaving);
        bytes memory upgradeTo = abi.encodeCall(UUPSUpgradeable.upgradeTo, (dedicated));

        _upgradeVaultTo(address(forwarder));
        _assertRefusedCheaply(leaving, calls[0]);

        // Nobody but the owner of the token takes it out.
        _assertReverts(
            leaving,
            TokenCall(Emma, upgradeTo),
            _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );

        // The owner does, and the vault is not asked.
        vm.startStateDiffRecording();
        _assertSucceeds(leaving, TokenCall(deployer, upgradeTo));
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertEq(_callsTo(accesses, _vault()), 0, "the beacon was asked");
        assertEq(_implementationSlot(leaving), dedicated);

        // The token is as it was and takes every sort of call again: a transfer, an approval, a
        // view, a mint by the vault and a pause by its owner.
        assertEq(IVersioned(leaving).version(), 9);
        assertEq(_state(leaving), leavingState);
        for (uint256 i; i < calls.length; ++i) {
            _assertSucceeds(leaving, calls[i]);
        }
        vm.prank(deployer);
        EssentialContract(leaving).unpause();
        // The token that stayed is stopped still.
        _assertRefusedCheaply(staying, calls[0]);

        // Once the vault names an implementation again, the token that stayed is as it was, and
        // the one that left comes back.
        _upgradeVaultTo(_newImpl(7));
        assertEq(_state(staying), stayingState);
        _mintAndBurnThroughVault(staying);

        vm.prank(deployer);
        UUPSUpgradeable(leaving).upgradeTo(address(forwarder));
        _assertIsForwardedBy(leaving, forwarder);
        assertEq(IVersioned(leaving).version(), 7);
        _mintAndBurnThroughVault(leaving);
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

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC20 at initializer version 1, plus the call
/// such a token moves with on mainnet.
contract TestBridgedTokenForwarder_beaconFailure_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderBeaconFailureTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }

    /// @dev `upgradeToAndCall(forwarder, init2())` is one transaction: either the token moves and
    /// gets its EIP-712 domain, or nothing happens. It cannot end up behind a forwarder that
    /// cannot run it, whether that forwarder is bound to a contract that never was a beacon or to
    /// a vault that is not a beacon yet.
    function test_upgradeToAndCall_RevertWhen_V1TokenMovesToForwarderWithoutWorkingBeacon() public {
        address token = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), token);
        address legacyImpl = _implementationSlot(token);
        bytes memory state = _state(token);
        address notOfBeacon = address(new BridgedTokenForwarder(address(resolver)));
        address vaultImpl = tVault.impl();
        address notBeaconImpl = resolver.impl();

        vm.expectRevert(bytes(DELEGATECALL_FAILED));
        _migrateAs(deployer, token, notOfBeacon);

        vm.prank(deployer);
        tVault.upgradeTo(notBeaconImpl);
        vm.expectRevert(bytes(DELEGATECALL_FAILED));
        _migrateAs(deployer, token, address(forwarder));

        // The token is a legacy token still, and works as one: it does not depend on the vault
        // being a beacon.
        assertEq(_implementationSlot(token), legacyImpl);
        assertEq(_initializedVersion(token), 1);
        assertEq(_state(token), state);
        _assertSucceeds(token, _transferCall());

        // Once the vault is a beacon, the same call moves it.
        vm.prank(deployer);
        UUPSUpgradeable(address(tVault)).upgradeTo(vaultImpl);
        _migrateAs(deployer, token, address(forwarder));
        _assertIsForwardedBy(token, forwarder);
        assertEq(_initializedVersion(token), 2);
        _mintAndBurnThroughVault(token);
    }
}

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC20 at initializer version 2.
contract TestBridgedTokenForwarder_beaconFailure_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderBeaconFailureTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_beaconFailure_ERC721 is
    ForwarderERC721Kit,
    ForwarderBeaconFailureTests
{
    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderBeaconFailureTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_beaconFailure_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderBeaconFailureTests
{
    function setUpOnEthereum() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnTaiko();
    }
}
