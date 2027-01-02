// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { EssentialContract, IVersioned } from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit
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
}

/// @dev `ForwarderFollowVaultTests` for a legacy ERC20. Which initializer version it was at makes no
/// difference once it has moved, so one of the two is run.
contract TestBridgedTokenForwarder_followVault_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderFollowVaultTests
{ }

/// @dev `ForwarderFollowVaultTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_followVault_ERC721 is
    ForwarderERC721Kit,
    ForwarderFollowVaultTests
{ }

/// @dev `ForwarderFollowVaultTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_followVault_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderFollowVaultTests
{ }
