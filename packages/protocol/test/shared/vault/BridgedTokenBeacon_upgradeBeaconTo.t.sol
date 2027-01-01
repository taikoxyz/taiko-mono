// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";

/// @dev Covers `BridgedTokenBase.upgradeBeaconTo`: the owner of a bridged token that a vault
/// deployed as a beacon proxy points that token at another beacon, so that it runs an
/// implementation other than the one the vault provides, or points it back at the vault.
/// @dev The tests are written once, against what the three kinds of bridged tokens have in common,
/// and run for each kind by the contracts at the end of this file, with the token kits the
/// `BridgedTokenForwarder` tests use. Tokens are deployed by the real vaults for messages
/// delivered through real bridges and the other beacon is an OpenZeppelin `UpgradeableBeacon`.
abstract contract UpgradeBeaconToTests is ForwarderKit {
    // ---------------------------------------------------------------
    // upgradeBeaconTo: pointing a token at another beacon
    // ---------------------------------------------------------------

    function test_upgradeBeaconTo_PointsTokenAtAnotherBeacon() public {
        address a = _bridgeInToken(0);
        address b = _bridgeInToken(1);
        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);
        address vaultTokenImpl = IBeacon(_vault()).implementation();
        UpgradeableBeacon beacon = _newBeacon(_newImpl(5));
        vm.expectRevert();
        IVersioned(a).version();

        vm.record();
        vm.expectEmit(a);
        emit IERC1967.BeaconUpgraded(address(beacon));
        vm.prank(deployer);
        BridgedTokenBase(a).upgradeBeaconTo(address(beacon));

        // The beacon slot is the one slot of the token that changed. The token is still a beacon
        // proxy without an implementation of its own...
        (, bytes32[] memory writes) = vm.accesses(a);
        assertEq(writes.length, 1);
        assertEq(writes[0], BEACON_SLOT);
        _assertIsBeaconProxyOf(a, address(beacon));

        // ...it runs the implementation of its new beacon, on the state it had.
        assertEq(IVersioned(a).version(), 5);
        assertEq(_state(a), stateA);

        // The other token of the vault and the vault itself are unaffected.
        _assertIsBeaconProxyOf(b, _vault());
        vm.expectRevert();
        IVersioned(b).version();
        assertEq(_state(b), stateB);
        assertEq(IBeacon(_vault()).implementation(), vaultTokenImpl);

        // The vault still mints and burns the token.
        _mintAndBurnThroughVault(a);
        _assertIsBeaconProxyOf(a, address(beacon));
    }

    function test_upgradeBeaconTo_TokenNoLongerFollowsVaultUpgrade() public {
        address a = _bridgeInToken(0);
        address b = _bridgeInToken(1);
        UpgradeableBeacon beacon = _pointAt(a, _newImpl(5));
        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);

        vm.record();
        _upgradeVaultTo(_newImpl(7));
        _assertNoStorageWrites(a);

        // The vault upgrade switched the token that follows the vault, and not the other one.
        assertEq(IVersioned(b).version(), 7);
        assertEq(IVersioned(a).version(), 5);
        _assertIsBeaconProxyOf(a, address(beacon));
        _assertIsBeaconProxyOf(b, _vault());
        assertEq(_state(a), stateA);
        assertEq(_state(b), stateB);

        // A token deployed afterwards follows the vault as well.
        address c = _bridgeInToken(2);
        _assertIsBeaconProxyOf(c, _vault());
        assertEq(IVersioned(c).version(), 7);

        // The upgraded vault still mints and burns the token that does not follow it.
        _mintAndBurnThroughVault(a);
        assertEq(IVersioned(a).version(), 5);
    }

    function test_upgradeBeaconTo_PointingBackAtVaultFollowsVaultAgain() public {
        address a = _bridgeInToken(0);
        bytes memory stateA = _state(a);
        UpgradeableBeacon beacon = _pointAt(a, _newImpl(5));

        // The vault moves on while the token does not follow it.
        _upgradeVaultTo(_newImpl(7));
        assertEq(IVersioned(a).version(), 5);

        vm.expectEmit(a);
        emit IERC1967.BeaconUpgraded(_vault());
        vm.prank(deployer);
        BridgedTokenBase(a).upgradeBeaconTo(_vault());

        // The token runs the implementation the vault provides now, on the state it had, and is
        // indistinguishable from a token that never left.
        _assertIsBeaconProxyOf(a, _vault());
        assertEq(IVersioned(a).version(), 7);
        assertEq(_state(a), stateA);

        // It follows the next vault upgrade, and no longer the beacon it left.
        _upgradeVaultTo(_newImpl(8));
        assertEq(IVersioned(a).version(), 8);
        address newImpl = _newImpl(9);
        vm.prank(beaconOwner);
        beacon.upgradeTo(newImpl);
        assertEq(IVersioned(a).version(), 8);
        assertEq(_state(a), stateA);

        _mintAndBurnThroughVault(a);
    }

    function test_upgradeBeaconTo_WorksWhileTokenIsPaused() public {
        address a = _bridgeInToken(0);
        vm.prank(deployer);
        BridgedTokenBase(a).pause();
        bytes memory stateA = _state(a);

        // A pause stops the token from moving. It does not stop its owner from changing the
        // beacon, in either direction, and changing the beacon does not lift the pause.
        UpgradeableBeacon beacon = _pointAt(a, _newImpl(5));
        _assertIsBeaconProxyOf(a, address(beacon));
        assertEq(IVersioned(a).version(), 5);
        assertTrue(BridgedTokenBase(a).paused());
        assertEq(_state(a), stateA);

        vm.prank(deployer);
        BridgedTokenBase(a).upgradeBeaconTo(_vault());
        _assertIsBeaconProxyOf(a, _vault());
        assertTrue(BridgedTokenBase(a).paused());
        assertEq(_state(a), stateA);

        // Its owner unpauses it under whichever implementation it runs.
        _pointAt(a, _newImpl(6));
        vm.prank(deployer);
        BridgedTokenBase(a).unpause();
        assertFalse(BridgedTokenBase(a).paused());
        _mintAndBurnThroughVault(a);
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: access control
    // ---------------------------------------------------------------

    function test_upgradeBeaconTo_RevertWhen_CallerIsNotTokenOwner() public {
        // The token has an owner of its own, who is not the owner of the vault, and a pending
        // owner.
        address a = _bridgeInToken(0);
        _transferTokenOwnership(a, Emma);
        vm.prank(Emma);
        BridgedTokenBase(a).transferOwnership(Frank);
        bytes memory stateA = _state(a);
        UpgradeableBeacon beacon = _newBeacon(_newImpl(5));

        // The vault owner, the vault, the bridge, a holder, the pending owner and the owner of the
        // beacon.
        address[6] memory callers =
            [deployer, _vault(), address(tBridge), Alice, Frank, beaconOwner];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(a).upgradeBeaconTo(address(beacon));
        }

        // The owner of the token.
        vm.prank(Emma);
        BridgedTokenBase(a).upgradeBeaconTo(address(beacon));
        _assertIsBeaconProxyOf(a, address(beacon));

        // The same goes for pointing it back at the vault: the vault and its owner cannot claim a
        // token back.
        address vault = _vault();
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(a).upgradeBeaconTo(vault);
        }
        _assertIsBeaconProxyOf(a, address(beacon));
        assertEq(_state(a), stateA);
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: beacons that are refused
    // ---------------------------------------------------------------

    function test_upgradeBeaconTo_RevertWhen_NewBeaconIsNotContract() public {
        address a = _bridgeInToken(0);
        bytes memory invalidBeacon = _error(BridgedTokenBase.BTOKEN_INVALID_BEACON.selector);

        _assertRefused(a, deployer, address(0), invalidBeacon);

        // An EOA.
        _assertRefused(a, deployer, Carol, invalidBeacon);
    }

    function test_upgradeBeaconTo_RevertWhen_BeaconImplementationHasNoCode() public {
        address a = _bridgeInToken(0);
        bytes memory invalidBeacon = _error(BridgedTokenBase.BTOKEN_INVALID_BEACON.selector);

        // A token delegating to an account without code would answer every call with success and
        // nothing else.
        _assertRefused(a, deployer, _beaconNaming(Carol), invalidBeacon);
        _assertRefused(a, deployer, _beaconNaming(address(0)), invalidBeacon);
    }

    function test_upgradeBeaconTo_RevertWhen_BeaconHasNoImplementationFunction() public {
        address a = _bridgeInToken(0);

        // Contracts that are not beacons: the resolver, the bridge, an implementation and the
        // token itself. The call to their `implementation()` reverts without a reason.
        address[4] memory notBeacons =
            [address(resolver), address(tBridge), IBeacon(_vault()).implementation(), a];
        for (uint256 i; i < notBeacons.length; ++i) {
            _assertRefused(a, deployer, notBeacons[i], "");
        }
    }

    /// @dev A token delegating to a proxy would run that proxy's fallback on its own storage,
    /// where the slots the proxy reads its implementation or beacon from mean something else. The
    /// proxies at hand all sit in front of a UUPS logic contract, which answers
    /// `proxiableUUID()` only when called directly.
    function test_upgradeBeaconTo_RevertWhen_BeaconImplementationIsProxy() public {
        address legacy = _deployLegacyToken(0);
        address a = _bridgeInToken(1);
        address b = _bridgeInToken(2);
        bytes memory delegated = _reason(MUST_NOT_DELEGATE);

        // Another token of the same vault, i.e. a beacon proxy.
        _assertRefused(a, deployer, _beaconNaming(b), delegated);

        // The token itself.
        _assertRefused(a, deployer, _beaconNaming(a), delegated);

        // A legacy token, i.e. an ERC-1967 proxy over a bridged token implementation.
        _assertRefused(a, deployer, _beaconNaming(legacy), delegated);

        // The vault proxy and the resolver proxy, which are UUPS proxies.
        _assertRefused(a, deployer, _beaconNaming(_vault()), delegated);
        _assertRefused(a, deployer, _beaconNaming(address(resolver)), delegated);
    }

    function test_upgradeBeaconTo_RevertWhen_BeaconImplementationIsNotUUPSLogicContract() public {
        address a = _bridgeInToken(0);

        // Contracts without `proxiableUUID()`: a canonical token, a beacon and this test contract.
        // The call to their `proxiableUUID()` reverts without a reason.
        address[3] memory notLogic =
            [_canonicalAddress(1), address(_newBeacon(_newImpl(5))), address(this)];
        for (uint256 i; i < notLogic.length; ++i) {
            _assertRefused(a, deployer, _beaconNaming(notLogic[i]), "");
        }

        // A contract whose `proxiableUUID()` is not the ERC-1967 implementation slot.
        _assertRefused(
            a,
            deployer,
            _beaconNaming(address(new LogicWithForeignProxiableUUID())),
            _error(BridgedTokenBase.BTOKEN_INVALID_BEACON.selector)
        );
    }

    /// @dev The beacon is looked at last. Somebody who is not the owner of the token learns
    /// nothing about the beacon it names: the answer is that it is not the owner.
    function test_upgradeBeaconTo_RevertWhen_NonOwnerNamesInvalidBeacon() public {
        address a = _bridgeInToken(0);
        address b = _bridgeInToken(1);
        _transferTokenOwnership(a, Emma);

        // No code, no `implementation()`, an implementation without code, a proxy and a contract
        // that is not a UUPS logic contract.
        address[5] memory invalidBeacons = [
            Carol,
            address(resolver),
            _beaconNaming(Carol),
            _beaconNaming(b),
            _beaconNaming(_canonicalAddress(1))
        ];
        // The vault owner, the vault and a holder.
        address[3] memory callers = [deployer, _vault(), Alice];
        for (uint256 i; i < invalidBeacons.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                _assertRefused(a, callers[j], invalidBeacons[i], _reason(NOT_OWNER));
            }
        }
    }

    /// @dev Pins the limit of the check on the beacon: it tells a UUPS logic contract from
    /// anything else, not a bridged token from another UUPS logic contract. The owner of a token
    /// who names a beacon over the wrong logic contract, here the implementation of the resolver,
    /// is not stopped, and a token running logic without `upgradeBeaconTo` behind a beacon that
    /// cannot change is beyond its owner's reach for good.
    function test_upgradeBeaconTo_AcceptsBeaconOverAnyUUPSLogicContract() public {
        address a = _bridgeInToken(0);
        address vault = _vault();
        address vaultTokenImpl = IBeacon(vault).implementation();
        address beacon = _beaconNaming(resolver.impl());

        vm.prank(deployer);
        BridgedTokenBase(a).upgradeBeaconTo(beacon);
        _assertIsBeaconProxyOf(a, beacon);

        // The token no longer has the function that could point it back at the vault.
        vm.prank(deployer);
        vm.expectRevert();
        BridgedTokenBase(a).upgradeBeaconTo(vault);
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        BridgedTokenBase(a).upgradeTo(vaultTokenImpl);
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: tokens that are not beacon proxies
    // ---------------------------------------------------------------

    function test_upgradeBeaconTo_RevertWhen_TokenIsLegacyERC1967Proxy() public {
        address legacy = _deployLegacyToken(0);
        address beacon = address(_newBeacon(_newImpl(5)));
        address vault = _vault();
        assertEq(BridgedTokenBase(legacy).owner(), deployer);

        // A legacy token has an implementation of its own and reads no beacon. Not even its owner
        // can give it one, be it the vault or another beacon.
        vm.prank(deployer);
        vm.expectRevert(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
        BridgedTokenBase(legacy).upgradeBeaconTo(beacon);
        vm.prank(deployer);
        vm.expectRevert(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
        BridgedTokenBase(legacy).upgradeBeaconTo(vault);

        // What it is given is not looked at: an account without code and a contract that is no
        // beacon are refused for the same reason.
        bytes memory notBeaconProxy = _error(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
        _assertRefused(legacy, deployer, Carol, notBeaconProxy);
        _assertRefused(legacy, deployer, address(resolver), notBeaconProxy);

        // Anybody else is turned away for not being the owner.
        vm.prank(Alice);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(legacy).upgradeBeaconTo(beacon);

        // Its owner keeps upgrading it the way it always could, and the vault keeps using it.
        address newImpl = _newImpl(6);
        vm.prank(deployer);
        BridgedTokenBase(legacy).upgradeTo(newImpl);
        assertEq(IVersioned(legacy).version(), 6);
        vm.prank(deployer);
        vm.expectRevert(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
        BridgedTokenBase(legacy).upgradeBeaconTo(beacon);
        _mintAndBurnThroughVault(legacy);
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: holdings
    // ---------------------------------------------------------------

    /// @dev Whoever holds whatever after a fuzzed sequence of calls, the holdings are the same
    /// before the token is pointed at another beacon, while it is, and after it has been pointed
    /// back at the vault.
    function testFuzz_upgradeBeaconTo_PreservesHoldings(uint256[8] memory _seeds) public {
        address token = _bridgeInToken(0);
        for (uint256 i; i < _seeds.length; ++i) {
            _perform(token, _fuzzedCall(token, _seeds[i]));
        }
        bytes memory holdings = _holdings(token);

        _pointAt(token, _newImpl(5));
        assertEq(IVersioned(token).version(), 5);
        assertEq(_holdings(token), holdings, "changed by override");

        _upgradeVaultTo(_newImpl(7));
        assertEq(_holdings(token), holdings, "changed by vault");

        vm.prank(deployer);
        BridgedTokenBase(token).upgradeBeaconTo(_vault());
        assertEq(IVersioned(token).version(), 7);
        assertEq(_holdings(token), holdings, "changed by return");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Points `_token`, as its owner, at a new beacon over `_impl`.
    function _pointAt(
        address _token,
        address _impl
    )
        internal
        returns (UpgradeableBeacon beacon_)
    {
        beacon_ = _newBeacon(_impl);
        address tokenOwner = BridgedTokenBase(_token).owner();
        vm.prank(tokenOwner);
        BridgedTokenBase(_token).upgradeBeaconTo(address(beacon_));
    }

    /// @dev Asserts that `_caller` cannot point `_token` at `_beacon`: the attempt reverts with
    /// exactly `_revertData`.
    function _assertRefused(
        address _token,
        address _caller,
        address _beacon,
        bytes memory _revertData
    )
        internal
    {
        _assertReverts(
            _token,
            TokenCall(_caller, abi.encodeCall(BridgedTokenBase.upgradeBeaconTo, (_beacon))),
            _revertData
        );
    }
}

/// @dev `UpgradeBeaconToTests` for the tokens the ERC20Vault deploys, plus what is specific to
/// bridged ERC20s.
contract TestBridgedERC20_upgradeBeaconTo is ForwarderERC20V2Kit, UpgradeBeaconToTests {
    /// @dev The vault deploys plain `BridgedERC20` tokens, as it does when deployed by
    /// `DeployProtocolOnL1`. The owner of one of them moves that token alone to `BridgedERC20V2`,
    /// through a beacon of its own, and completes the move with `init2()`, which a vault upgrade
    /// cannot do for a token.
    function test_upgradeBeaconTo_MovesSingleBridgedERC20TokenToV2() public {
        vm.chainId(taikoChainId);
        _upgradeVault(address(new BridgedERC20(address(tVault))));
        BridgedERC20V2 a = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        BridgedERC20V2 b = BridgedERC20V2(_bridgeIn(eTokenB, Bob, Bob, 1_000_000));
        assertEq(_initializedVersion(address(a)), 1);
        vm.expectRevert();
        a.DOMAIN_SEPARATOR();

        // The plain `BridgedERC20` has `upgradeBeaconTo` as well.
        UpgradeableBeacon beacon =
            _pointAt(address(a), address(new BridgedERC20V2(address(tVault))));
        vm.prank(deployer);
        a.init2();

        _assertIsBeaconProxyOf(address(a), address(beacon));
        assertEq(_initializedVersion(address(a)), 2);
        assertEq(a.DOMAIN_SEPARATOR(), _domainSeparator(address(a), "Token A", "1"));
        assertEq(a.balanceOf(Alice), 100 ether);
        assertEq(a.owner(), deployer);

        // `permit` works on that token...
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, a.DOMAIN_SEPARATOR(), Bob, 1 ether, 0, deadline);
        a.permit(Alice, Bob, 1 ether, deadline, v, r, s);
        assertEq(a.allowance(Alice, Bob), 1 ether);

        // ...while the other token still runs the plain `BridgedERC20` of the vault.
        assertEq(_initializedVersion(address(b)), 1);
        vm.expectRevert();
        b.DOMAIN_SEPARATOR();

        // The vault, which provides the plain `BridgedERC20`, mints and burns both.
        _mintAndBurnThroughVault(address(a));
        assertEq(_bridgeIn(eTokenB, Bob, Bob, 5), address(b));
    }
}

/// @dev `UpgradeBeaconToTests` for the tokens the ERC721Vault deploys.
contract TestBridgedERC721_upgradeBeaconTo is ForwarderERC721Kit, UpgradeBeaconToTests { }

/// @dev `UpgradeBeaconToTests` for the tokens the ERC1155Vault deploys, plus what choosing the
/// implementation means for the supply of a token.
contract TestBridgedERC1155_upgradeBeaconTo is ForwarderERC1155Kit, UpgradeBeaconToTests {
    /// @dev Pins what the owner of a token is trusted with now that it chooses the implementation:
    /// the supply of the token, hence the canonical tokens the other chain holds for it. Under the
    /// vault's implementation only the vault mints a bridged ERC1155. Its owner needs nothing but
    /// the stock implementation, bound to itself instead of the vault, to mint, and can then have
    /// the vault burn what it minted for canonical tokens other users locked. The owner of a
    /// legacy token has the same power through `upgradeTo`. A token's owner is the owner the vault
    /// had when it deployed the token, also after the vault changed hands.
    function test_upgradeBeaconTo_TokenOwnerControlsSupplyOfItsToken() public {
        BridgedERC1155 token = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, 1, 100));
        assertEq(eNftA.balanceOf(address(eVault), 1), 100);
        _transferTokenOwnership(address(token), Emma);

        // Under the vault's implementation the owner of the token cannot mint.
        vm.prank(Emma);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mintBatch(Emma, _toArray(1), _toArray(60));

        // Under an implementation that takes the owner for the vault it can...
        _pointAt(address(token), address(new BridgedERC1155(Emma)));
        vm.prank(Emma);
        token.mintBatch(Emma, _toArray(1), _toArray(60));
        assertEq(token.balanceOf(Emma, 1), 60);

        // ...while the vault cannot: a delivery for the token fails and stays retriable.
        IBridge.Message memory message = _sendToTaiko(eNftA, Bob, Bob, _toArray(1), _toArray(5));
        vm.chainId(taikoChainId);
        vm.prank(Bob);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);

        // Back on the vault's implementation the vault delivers again, and burns what the owner
        // minted like any other balance: the owner receives canonical tokens it never locked.
        vm.prank(Emma);
        token.upgradeBeaconTo(address(tVault));
        vm.prank(Bob);
        tBridge.retryMessage(message, false);
        assertEq(token.balanceOf(Bob, 1), 5);

        _deliver(_sendToEthereum(address(token), Emma, Emma, 1, 60));
        assertEq(eNftA.balanceOf(Emma, 1), 60);
        assertEq(eNftA.balanceOf(address(eVault), 1), 45);
        vm.chainId(taikoChainId);
        assertEq(token.balanceOf(Alice, 1) + token.balanceOf(Bob, 1), 105);
    }
}
