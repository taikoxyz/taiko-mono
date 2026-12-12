// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedTokenBeaconTestBase,
    EssentialContract,
    IVersioned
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
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";

/// @dev Covers what the forwarder is for: a legacy token that moved to it follows the bridged
/// token implementation of its vault, exactly as the tokens the vault deployed as beacon proxies
/// do. One upgrade of the vault switches all of them, touches none of them, and leaves every
/// token its state and its owner.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderFollowVaultTests is ForwarderKit {
    function test_upgradeTo_OfVaultSwitchesForwardedAndBeaconProxyTokensTogether() public {
        // Two legacy tokens behind the forwarder, one of them owned by somebody else than the
        // vault owner, and a beacon proxy token.
        address a = _deployForwardedToken(0);
        address b = _deployLegacyToken(1);
        assertEq(_bridgeInToken(1), b);
        _transferTokenOwnership(b, Emma);
        _migrateAs(Emma, b, address(forwarder));
        address c = _bridgeInToken(2);
        _assertIsBeaconProxyOf(c, _vault());

        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);
        bytes memory stateC = _state(c);
        address[3] memory tokens = [a, b, c];
        for (uint256 i; i < tokens.length; ++i) {
            vm.expectRevert();
            IVersioned(tokens[i]).version();
        }

        // A single transaction of the vault owner, which touches none of the tokens and not the
        // forwarder either.
        address newImpl = _newImpl(7);
        vm.record();
        _upgradeVaultTo(newImpl);

        assertEq(IBeacon(_vault()).implementation(), newImpl);
        _assertNoStorageWrites(address(forwarder));
        for (uint256 i; i < tokens.length; ++i) {
            _assertNoStorageWrites(tokens[i]);
            assertEq(IVersioned(tokens[i]).version(), 7);
        }
        _assertIsForwardedBy(a, forwarder);
        _assertIsForwardedBy(b, forwarder);
        _assertIsBeaconProxyOf(c, _vault());

        // Every piece of per-token state survived, the owner of each token included.
        assertEq(_state(a), stateA, "state of A");
        assertEq(_state(b), stateB, "state of B");
        assertEq(_state(c), stateC, "state of C");
        assertEq(BridgedTokenBase(a).owner(), deployer);
        assertEq(BridgedTokenBase(b).owner(), Emma);

        // And it is still live state under the new implementation.
        _assertSucceeds(a, _transferCall());
        _assertSucceeds(b, _transferCall());
        _mintAndBurnThroughVault(a);
        _mintAndBurnThroughVault(b);
        _mintAndBurnThroughVault(c);
    }

    function test_upgradeTo_OfVaultIsFollowedEveryTime() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        bytes memory state = _state(forwarded);
        address original = IBeacon(_vault()).implementation();
        address five = _newImpl(5);
        address six = _newImpl(6);

        // Forth, forth again, back to an earlier implementation and back to the one the vault
        // started with, which has no `version()`.
        address[5] memory implementations = [five, six, five, original, six];
        uint256[5] memory versions = [uint256(5), 6, 5, 0, 6];
        for (uint256 i; i < implementations.length; ++i) {
            vm.record();
            _upgradeVaultTo(implementations[i]);
            _assertNoStorageWrites(forwarded);

            if (versions[i] == 0) {
                vm.expectRevert();
                IVersioned(forwarded).version();
                vm.expectRevert();
                IVersioned(viaBeacon).version();
            } else {
                assertEq(IVersioned(forwarded).version(), versions[i]);
                assertEq(IVersioned(viaBeacon).version(), versions[i]);
            }
            _assertIsForwardedBy(forwarded, forwarder);
            assertEq(_state(forwarded), state);
        }

        _mintAndBurnThroughVault(forwarded);
    }

    function test_upgradeTo_OfVaultDoesNotSwitchLegacyTokenLeftBehind() public {
        address forwarded = _deployForwardedToken(0);
        address left = _deployLegacyToken(1);
        assertEq(_bridgeInToken(1), left);
        address legacyImpl = _implementationSlot(left);
        bytes memory state = _state(left);

        vm.record();
        _upgradeVaultTo(_newImpl(7));
        _assertNoStorageWrites(left);

        // The token that moved to the forwarder switched. The one that did not still runs the
        // implementation of its own, and nothing happened to it.
        assertEq(IVersioned(forwarded).version(), 7);
        vm.expectRevert();
        IVersioned(left).version();
        assertEq(_implementationSlot(left), legacyImpl);
        assertEq(EssentialContract(left).impl(), legacyImpl);
        assertEq(_state(left), state);
        _mintAndBurnThroughVault(left);

        // It follows from the moment its owner moves it.
        _migrateAs(deployer, left, address(forwarder));
        assertEq(IVersioned(left).version(), 7);
        _upgradeVaultTo(_newImpl(8));
        assertEq(IVersioned(left).version(), 8);
        assertEq(IVersioned(forwarded).version(), 8);
    }

    /// @dev The owner of a token keeps the token; the implementation it runs is in the hands of
    /// the owner of the vault, as it is for a beacon proxy token.
    function test_upgradeTo_OfVaultRevertWhen_CallerIsOwnerOfForwardedToken() public {
        address token = _deployForwardedToken(0);
        _transferTokenOwnership(token, Emma);
        address vault = _vault();
        address vaultImpl = EssentialContract(vault).impl();
        address tokenImpl = IBeacon(vault).implementation();

        // The owner of the token, a holder, the token and the forwarder.
        address[4] memory callers = [Emma, Alice, token, address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            EssentialContract(vault).upgradeTo(vaultImpl);
        }
        assertEq(IBeacon(vault).implementation(), tokenImpl);

        // The owner of the vault, who is not the owner of the token.
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(token).version(), 7);
        assertEq(BridgedTokenBase(token).owner(), Emma);
    }

    function test_upgradeTo_OfVaultIsFollowedByPausedForwardedToken() public {
        address token = _deployForwardedToken(0);
        vm.prank(deployer);
        BridgedTokenBase(token).pause();
        bytes memory state = _state(token);

        // A pause stops the token from moving. It does not stop it from following the vault, and
        // following the vault does not lift the pause.
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(token).version(), 7);
        assertTrue(BridgedTokenBase(token).paused());
        assertEq(_state(token), state);
        _assertReverts(
            token, _transferCall(), _error(EssentialContract.INVALID_PAUSE_STATUS.selector)
        );

        vm.prank(deployer);
        BridgedTokenBase(token).unpause();
        _mintAndBurnThroughVault(token);
    }

    /// @dev Whatever the holders did with the token before, a switch of implementation leaves
    /// every holding and every approval where it was.
    function testFuzz_upgradeTo_OfVaultPreservesHoldingsOfForwardedToken(
        uint256[8] memory _seeds,
        uint256 _version
    )
        public
    {
        address token = _deployForwardedToken(0);
        for (uint256 i; i < _seeds.length; ++i) {
            TokenCall memory call = _fuzzedCall(token, _seeds[i]);
            _perform(token, call);
        }
        bytes memory holdings = _holdings(token);
        bytes memory state = _state(token);

        _upgradeVaultTo(_newImpl(_version));

        assertEq(IVersioned(token).version(), _version);
        assertEq(_holdings(token), holdings, "holdings changed");
        assertEq(_state(token), state, "state changed");
        _assertIsForwardedBy(token, forwarder);
    }
}

/// @dev `ForwarderFollowVaultTests` for a legacy ERC20 at initializer version 1.
contract TestBridgedTokenForwarder_followVault_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderFollowVaultTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderFollowVaultTests` for a legacy ERC20 at initializer version 2.
contract TestBridgedTokenForwarder_followVault_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderFollowVaultTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderFollowVaultTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_followVault_ERC721 is
    ForwarderERC721Kit,
    ForwarderFollowVaultTests
{
    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderFollowVaultTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_followVault_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderFollowVaultTests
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
