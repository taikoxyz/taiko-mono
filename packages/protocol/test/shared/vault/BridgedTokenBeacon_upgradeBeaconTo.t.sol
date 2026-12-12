// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";

/// @dev Covers `BridgedTokenBase.upgradeBeaconTo`: the owner of a bridged token that a vault
/// deployed as a beacon proxy points that token at another beacon, so that it runs an
/// implementation other than the one the vault provides, or points it back at the vault.
/// @dev The tests are written once, against what the three kinds of bridged tokens have in common,
/// and run for each kind by the contracts at the end of this file, which say how a token of their
/// kind is bridged in, observed and moved. Tokens are deployed by the real vaults for messages
/// delivered through real bridges and the other beacon is an OpenZeppelin `UpgradeableBeacon`.
abstract contract UpgradeBeaconToTests is BridgedTokenBeaconTestBase {
    /// @dev Owns the beacons the tokens are pointed at. It owns no token and no vault.
    address internal beaconOwner = Grace;

    // ---------------------------------------------------------------
    // What a kind of bridged token has to provide
    // ---------------------------------------------------------------

    /// @dev The Taiko vault, which deploys the bridged tokens and is their beacon.
    function _vault() internal view virtual returns (address);

    /// @dev Deploys a bridged token implementation bound to the Taiko vault whose `version()`
    /// returns `_version`.
    function _newImpl(uint256 _version) internal virtual returns (address);

    /// @dev Upgrades the Taiko vault, as its owner, to an implementation that names `_impl`.
    function _upgradeVaultTo(address _impl) internal virtual;

    /// @dev The address of the canonical token number `_index` (0, 1 or 2) on Ethereum.
    function _canonicalAddress(uint256 _index) internal view virtual returns (address);

    /// @dev Bridges the canonical token number `_index` (0, 1 or 2) in to Alice and gives the
    /// bridged token balances and approvals. Returns the bridged token, on Taiko.
    function _bridgeInToken(uint256 _index) internal virtual returns (address);

    /// @dev Everything observable a bridged token holds: metadata, owner, pause, holdings and
    /// approvals of Alice, Bob and Carol.
    function _state(address _token) internal view virtual returns (bytes memory);

    /// @dev Delivers one message from Ethereum that makes the vault mint `_token` and one message
    /// to Ethereum for which the vault burns it, and asserts both took effect. Returns on Taiko.
    function _mintAndBurnThroughVault(address _token) internal virtual;

    /// @dev Deploys a bridged token for the canonical token number 0 the way the vault did before
    /// it became a beacon: as an ERC-1967 proxy over an implementation of its own.
    function _deployLegacyToken() internal virtual returns (address);

    /// @dev Bridges a holding derived from `_value` of the canonical token number 0 in to the
    /// holder derived from `_holderSeed`. Returns the bridged token, on Taiko.
    function _bridgeInFuzzed(uint256 _holderSeed, uint256 _value) internal virtual returns (address);

    /// @dev What the holders derived from `_holderSeeds` hold of `_token`.
    function _fuzzedHoldings(
        address _token,
        uint256[3] memory _holderSeeds,
        uint256[3] memory _values
    )
        internal
        view
        virtual
        returns (bytes memory);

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

    function test_upgradeBeaconTo_BeaconUpgradeChangesOnlyTokenPointedAtIt() public {
        address a = _bridgeInToken(0);
        address b = _bridgeInToken(1);
        UpgradeableBeacon beacon = _pointAt(a, _newImpl(5));
        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);
        address vaultTokenImpl = IBeacon(_vault()).implementation();
        address newImpl = _newImpl(9);

        // The beacon belongs to its owner: the owner of the token chose the beacon, but does not
        // choose its implementation.
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        beacon.upgradeTo(newImpl);

        vm.record();
        vm.prank(beaconOwner);
        beacon.upgradeTo(newImpl);
        _assertNoStorageWrites(a);

        assertEq(IVersioned(a).version(), 9);
        _assertIsBeaconProxyOf(a, address(beacon));
        assertEq(_state(a), stateA);

        // Neither the other token nor the vault moved.
        vm.expectRevert();
        IVersioned(b).version();
        assertEq(_state(b), stateB);
        assertEq(IBeacon(_vault()).implementation(), vaultTokenImpl);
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

    function test_upgradeTo_RevertWhen_CalledOnTokenPointedAtAnotherBeacon() public {
        address a = _bridgeInToken(0);
        UpgradeableBeacon beacon = _pointAt(a, _newImpl(5));
        address newImpl = _newImpl(6);

        // Changing the beacon did not turn the token into a UUPS proxy.
        address[3] memory callers = [deployer, _vault(), beaconOwner];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
            BridgedTokenBase(a).upgradeTo(newImpl);

            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
            BridgedTokenBase(a).upgradeToAndCall(newImpl, "");
        }

        _assertIsBeaconProxyOf(a, address(beacon));
        assertEq(IVersioned(a).version(), 5);
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: access control
    // ---------------------------------------------------------------

    function test_upgradeBeaconTo_RevertWhen_CallerIsNotTokenOwner() public {
        // The token has an owner of its own, who is not the owner of the vault.
        address a = _bridgeInToken(0);
        _transferTokenOwnership(a, Emma);
        bytes memory stateA = _state(a);
        UpgradeableBeacon beacon = _newBeacon(_newImpl(5));

        // The vault owner, the vault, the bridge, a holder and the owner of the beacon.
        address[5] memory callers = [deployer, _vault(), address(tBridge), Alice, beaconOwner];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(a).upgradeBeaconTo(address(beacon));
        }
        _assertIsBeaconProxyOf(a, _vault());
        assertEq(_state(a), stateA);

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

    function test_upgradeBeaconTo_FollowsTokenOwnership() public {
        address a = _bridgeInToken(0);
        UpgradeableBeacon beacon = _newBeacon(_newImpl(5));

        // While the transfer of the token is pending, the pending owner has no say yet and the
        // owner still has.
        vm.prank(deployer);
        BridgedTokenBase(a).transferOwnership(Emma);
        vm.prank(Emma);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(a).upgradeBeaconTo(address(beacon));
        vm.prank(deployer);
        BridgedTokenBase(a).upgradeBeaconTo(address(beacon));
        _assertIsBeaconProxyOf(a, address(beacon));

        // Once it is accepted, it is the other way round. Changing the beacon did not disturb the
        // pending transfer.
        assertEq(BridgedTokenBase(a).pendingOwner(), Emma);
        vm.prank(Emma);
        BridgedTokenBase(a).acceptOwnership();
        address vault = _vault();
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(a).upgradeBeaconTo(vault);
        vm.prank(Emma);
        BridgedTokenBase(a).upgradeBeaconTo(vault);
        _assertIsBeaconProxyOf(a, vault);
    }

    function testFuzz_upgradeBeaconTo_RevertWhen_CallerIsNotTokenOwner(
        address _caller,
        address _anyBeacon
    )
        public
    {
        vm.assume(_caller != deployer);
        assumeNotForgeAddress(_caller);
        address a = _bridgeInToken(0);
        address beacon = address(_newBeacon(_newImpl(5)));

        // Whatever beacon it names, a valid one included.
        vm.prank(_caller);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(a).upgradeBeaconTo(_anyBeacon);

        vm.prank(_caller);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(a).upgradeBeaconTo(beacon);

        _assertIsBeaconProxyOf(a, _vault());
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
        address legacy = _deployLegacyToken();
        address a = _bridgeInToken(1);
        address b = _bridgeInToken(2);
        bytes memory delegated = "UUPSUpgradeable: must not be called through delegatecall";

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
                _assertRefused(a, callers[j], invalidBeacons[i], bytes(NOT_OWNER));
            }
        }
    }

    /// @dev Nor does the owner of a legacy token learn anything about the beacon it names: the
    /// answer is that the token is not a beacon proxy.
    function test_upgradeBeaconTo_RevertWhen_LegacyTokenOwnerNamesInvalidBeacon() public {
        address legacy = _deployLegacyToken();
        // The vault mints the legacy token for the canonical token number 0.
        assertEq(_bridgeInToken(0), legacy);
        address b = _bridgeInToken(1);
        bytes memory notBeaconProxy = _error(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);

        address[5] memory invalidBeacons = [
            Carol,
            address(resolver),
            _beaconNaming(Carol),
            _beaconNaming(b),
            _beaconNaming(_canonicalAddress(1))
        ];
        for (uint256 i; i < invalidBeacons.length; ++i) {
            _assertRefused(legacy, deployer, invalidBeacons[i], notBeaconProxy);
        }

        // A valid beacon is refused for the same reason, and anybody else for not being the owner.
        _assertRefused(legacy, deployer, _vault(), notBeaconProxy);
        _assertRefused(legacy, deployer, address(_newBeacon(_newImpl(5))), notBeaconProxy);
        _assertRefused(legacy, Alice, Carol, bytes(NOT_OWNER));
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
        _assertIsBeaconProxyOf(a, beacon);
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: tokens that are not beacon proxies
    // ---------------------------------------------------------------

    function test_upgradeBeaconTo_RevertWhen_TokenIsLegacyERC1967Proxy() public {
        address legacy = _deployLegacyToken();
        address legacyImpl = _implementationSlot(legacy);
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

        // Anybody else is turned away for not being the owner.
        vm.prank(Alice);
        vm.expectRevert(bytes(NOT_OWNER));
        BridgedTokenBase(legacy).upgradeBeaconTo(beacon);

        assertEq(vm.load(legacy, BEACON_SLOT), bytes32(0));
        assertEq(_implementationSlot(legacy), legacyImpl);
        assertEq(BridgedTokenBase(legacy).impl(), legacyImpl);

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

    function test_upgradeBeaconTo_RevertWhen_CalledOnImplementation() public {
        vm.chainId(taikoChainId);
        address impl = IBeacon(_vault()).implementation();
        address beacon = address(_newBeacon(_newImpl(5)));

        // An implementation contract has no owner, so there is nobody who could call it.
        assertEq(BridgedTokenBase(impl).owner(), address(0));
        address[4] memory callers = [deployer, _vault(), Emma, beaconOwner];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(impl).upgradeBeaconTo(beacon);
        }
        assertEq(vm.load(impl, BEACON_SLOT), bytes32(0));
    }

    // ---------------------------------------------------------------
    // upgradeBeaconTo: holdings
    // ---------------------------------------------------------------

    /// @dev Whatever is held by whomever, the holdings are the same before the token is pointed
    /// at another beacon, while it is, and after it has been pointed back at the vault.
    function testFuzz_upgradeBeaconTo_PreservesHoldings(
        uint256[3] memory _holderSeeds,
        uint256[3] memory _values
    )
        public
    {
        vm.assume(_values[0] != _values[1]);
        vm.assume(_values[0] != _values[2]);
        vm.assume(_values[1] != _values[2]);

        address token;
        for (uint256 i; i < 3; ++i) {
            token = _bridgeInFuzzed(_holderSeeds[i], _values[i]);
        }
        bytes memory holdings = _fuzzedHoldings(token, _holderSeeds, _values);

        _pointAt(token, _newImpl(5));
        assertEq(IVersioned(token).version(), 5);
        assertEq(_fuzzedHoldings(token, _holderSeeds, _values), holdings, "changed by override");

        _upgradeVaultTo(_newImpl(7));
        assertEq(_fuzzedHoldings(token, _holderSeeds, _values), holdings, "changed by vault");

        vm.prank(deployer);
        BridgedTokenBase(token).upgradeBeaconTo(_vault());
        assertEq(IVersioned(token).version(), 7);
        assertEq(_fuzzedHoldings(token, _holderSeeds, _values), holdings, "changed by return");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Deploys an `UpgradeableBeacon` over `_impl`, owned by `beaconOwner`.
    function _newBeacon(address _impl) internal returns (UpgradeableBeacon beacon_) {
        vm.prank(beaconOwner);
        beacon_ = new UpgradeableBeacon(_impl);
        assertEq(beacon_.owner(), beaconOwner);
    }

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

    /// @dev Deploys a beacon that names `_impl` as its implementation, whatever `_impl` is.
    function _beaconNaming(address _impl) internal returns (address) {
        return address(new BeaconNamingAnyImplementation(_impl));
    }

    /// @dev The revert data of a custom error without arguments.
    function _error(bytes4 _selector) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(_selector);
    }

    /// @dev Asserts that `_caller` cannot point `_token` at `_beacon` and that the attempt leaves
    /// the token as it was: it reverts with `_revertData` (with anything if empty), writes no
    /// storage slot of the token, emits nothing, and the ERC-1967 beacon and implementation slots
    /// and the state of the token are what they were.
    function _assertRefused(
        address _token,
        address _caller,
        address _beacon,
        bytes memory _revertData
    )
        internal
    {
        bytes32 beaconSlot = vm.load(_token, BEACON_SLOT);
        bytes32 implementationSlot = vm.load(_token, IMPLEMENTATION_SLOT);
        bytes memory state = _state(_token);

        vm.recordLogs();
        vm.record();
        vm.prank(_caller);
        if (_revertData.length == 0) vm.expectRevert();
        else vm.expectRevert(_revertData);
        BridgedTokenBase(_token).upgradeBeaconTo(_beacon);

        assertEq(vm.getRecordedLogs().length, 0, "event emitted");
        _assertNoStorageWrites(_token);
        assertEq(vm.load(_token, BEACON_SLOT), beaconSlot, "beacon slot changed");
        assertEq(vm.load(_token, IMPLEMENTATION_SLOT), implementationSlot, "impl slot changed");
        assertEq(_state(_token), state, "state changed");
    }

    /// @dev Hands `_token` over to `_newOwner` in the two steps `Ownable2Step` takes.
    function _transferTokenOwnership(address _token, address _newOwner) internal {
        address tokenOwner = BridgedTokenBase(_token).owner();
        vm.prank(tokenOwner);
        BridgedTokenBase(_token).transferOwnership(_newOwner);
        vm.prank(_newOwner);
        BridgedTokenBase(_token).acceptOwnership();
        assertEq(BridgedTokenBase(_token).owner(), _newOwner);
    }

    function _fuzzedHolder(uint256 _holderSeed) internal pure returns (address) {
        return vm.addr(bound(_holderSeed, 1, type(uint128).max));
    }
}

/// @dev `UpgradeBeaconToTests` for the tokens the ERC20Vault deploys, plus what is specific to
/// bridged ERC20s.
contract TestBridgedERC20_upgradeBeaconTo is BridgedERC20BeaconTestBase, UpgradeBeaconToTests {
    function setUpOnEthereum()
        internal
        override(BridgedERC20BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC20BeaconTestBase.setUpOnEthereum();
    }

    function setUpOnTaiko()
        internal
        override(BridgedERC20BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC20BeaconTestBase.setUpOnTaiko();
    }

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
            _pointAt(address(a), address(new BridgedERC20V2(address(tVault), false)));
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

    function _vault() internal view override returns (address) {
        return address(tVault);
    }

    function _newImpl(uint256 _version) internal override returns (address) {
        return address(new BridgedERC20V2_VersionedAs(address(tVault), _version));
    }

    function _upgradeVaultTo(address _impl) internal override {
        _upgradeVault(_impl);
    }

    function _bridgeInToken(uint256 _index) internal override returns (address token_) {
        token_ = _bridgeIn(_canonicalToken(_index), Alice, Alice, 100 ether);
        BridgedERC20V2 token = BridgedERC20V2(token_);

        vm.prank(Alice);
        assertTrue(token.transfer(Bob, 25 ether));
        vm.prank(Alice);
        token.approve(Carol, 10 ether);

        // A used permit nonce.
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, token.DOMAIN_SEPARATOR(), Bob, 3 ether, 0, deadline);
        token.permit(Alice, Bob, 3 ether, deadline, v, r, s);
    }

    function _state(address _token) internal view override returns (bytes memory) {
        BridgedERC20V2 token = BridgedERC20V2(_token);
        (address srcToken, uint256 srcChainId) = token.canonical();
        return bytes.concat(
            abi.encode(token.name(), token.symbol(), token.decimals(), srcToken, srcChainId),
            abi.encode(token.owner(), token.pendingOwner(), token.paused()),
            abi.encode(
                token.totalSupply(),
                token.balanceOf(Alice),
                token.balanceOf(Bob),
                token.balanceOf(Carol)
            ),
            abi.encode(
                token.allowance(Alice, Bob),
                token.allowance(Alice, Carol),
                token.nonces(Alice),
                token.DOMAIN_SEPARATOR()
            ),
            abi.encode(
                token.migratingAddress(), token.migratingInbound(), _initializedVersion(_token)
            )
        );
    }

    function _mintAndBurnThroughVault(address _token) internal override {
        BridgedERC20 token = BridgedERC20(_token);
        CanonicalERC20Token canonicalToken = CanonicalERC20Token(token.srcToken());
        uint256 supply = token.totalSupply();
        uint256 balance = token.balanceOf(Alice);
        uint256 released = canonicalToken.balanceOf(David);

        assertEq(_bridgeIn(canonicalToken, Alice, Alice, 5 ether), _token);
        assertEq(token.balanceOf(Alice), balance + 5 ether);

        _deliver(_sendToEthereum(_token, Alice, David, 2 ether));
        assertEq(canonicalToken.balanceOf(David), released + 2 ether);
        vm.chainId(taikoChainId);
        assertEq(token.balanceOf(Alice), balance + 3 ether);
        assertEq(token.totalSupply(), supply + 3 ether);
    }

    function _deployLegacyToken() internal override returns (address) {
        vm.chainId(taikoChainId);
        return
            _deployLegacyBridgedToken(eTokenA, address(new BridgedERC20V2(address(tVault), false)));
    }

    function _bridgeInFuzzed(
        uint256 _holderSeed,
        uint256 _value
    )
        internal
        override
        returns (address)
    {
        address holder = _fuzzedHolder(_holderSeed);
        return _bridgeIn(eTokenA, holder, holder, bound(_value, 1, type(uint96).max));
    }

    function _fuzzedHoldings(
        address _token,
        uint256[3] memory _holderSeeds,
        uint256[3] memory
    )
        internal
        view
        override
        returns (bytes memory)
    {
        IERC20 token = IERC20(_token);
        return abi.encode(
            token.totalSupply(),
            token.balanceOf(_fuzzedHolder(_holderSeeds[0])),
            token.balanceOf(_fuzzedHolder(_holderSeeds[1])),
            token.balanceOf(_fuzzedHolder(_holderSeeds[2]))
        );
    }

    function _canonicalAddress(uint256 _index) internal view override returns (address) {
        return address(_canonicalToken(_index));
    }

    function _canonicalToken(uint256 _index) private view returns (CanonicalERC20Token) {
        return _index == 0 ? eTokenA : _index == 1 ? eTokenB : eTokenC;
    }
}

/// @dev `UpgradeBeaconToTests` for the tokens the ERC721Vault deploys.
contract TestBridgedERC721_upgradeBeaconTo is BridgedERC721BeaconTestBase, UpgradeBeaconToTests {
    /// @dev The next token id `_mintAndBurnThroughVault` bridges, apart from the ids the tests use.
    uint256 private nextTokenId = 1000;

    function setUpOnEthereum()
        internal
        override(BridgedERC721BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC721BeaconTestBase.setUpOnEthereum();
    }

    function setUpOnTaiko()
        internal
        override(BridgedERC721BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC721BeaconTestBase.setUpOnTaiko();
    }

    function _vault() internal view override returns (address) {
        return address(tVault);
    }

    function _newImpl(uint256 _version) internal override returns (address) {
        return address(new BridgedERC721_VersionedAs(address(tVault), _version));
    }

    function _upgradeVaultTo(address _impl) internal override {
        _upgradeVault(_impl);
    }

    function _bridgeInToken(uint256 _index) internal override returns (address token_) {
        uint256[] memory tokenIds = new uint256[](3);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        tokenIds[2] = 3;
        token_ = _bridgeIn(_canonicalToken(_index), Alice, Alice, tokenIds);
        BridgedERC721 token = BridgedERC721(token_);

        vm.prank(Alice);
        token.transferFrom(Alice, Bob, 3);
        vm.prank(Alice);
        token.approve(Carol, 1);
        vm.prank(Bob);
        token.setApprovalForAll(Carol, true);
    }

    function _state(address _token) internal view override returns (bytes memory) {
        BridgedERC721 token = BridgedERC721(_token);
        (address srcToken, uint256 srcChainId) = token.canonical();
        return bytes.concat(
            abi.encode(token.name(), token.symbol(), token.tokenURI(1), srcToken, srcChainId),
            abi.encode(token.owner(), token.pendingOwner(), token.paused()),
            abi.encode(token.ownerOf(1), token.ownerOf(2), token.ownerOf(3)),
            abi.encode(token.balanceOf(Alice), token.balanceOf(Bob), token.balanceOf(Carol)),
            abi.encode(
                token.getApproved(1),
                token.getApproved(3),
                token.isApprovedForAll(Alice, Carol),
                token.isApprovedForAll(Bob, Carol),
                _initializedVersion(_token)
            )
        );
    }

    function _mintAndBurnThroughVault(address _token) internal override {
        BridgedERC721 token = BridgedERC721(_token);
        CanonicalERC721Token canonicalToken = CanonicalERC721Token(token.srcToken());
        uint256 tokenId = nextTokenId++;

        assertEq(_bridgeIn(canonicalToken, Alice, Alice, tokenId), _token);
        assertEq(token.ownerOf(tokenId), Alice);
        assertEq(canonicalToken.ownerOf(tokenId), address(eVault));

        _deliver(_sendToEthereum(_token, Alice, David, tokenId));
        assertEq(canonicalToken.ownerOf(tokenId), David);
        vm.chainId(taikoChainId);
        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(tokenId);
    }

    function _deployLegacyToken() internal override returns (address) {
        vm.chainId(taikoChainId);
        return _deployLegacyBridgedToken(eNftA, address(new BridgedERC721(address(tVault))));
    }

    function _bridgeInFuzzed(
        uint256 _holderSeed,
        uint256 _value
    )
        internal
        override
        returns (address)
    {
        address holder = _fuzzedHolder(_holderSeed);
        return _bridgeIn(eNftA, holder, holder, _value);
    }

    function _fuzzedHoldings(
        address _token,
        uint256[3] memory _holderSeeds,
        uint256[3] memory _values
    )
        internal
        view
        override
        returns (bytes memory)
    {
        IERC721 token = IERC721(_token);
        return bytes.concat(
            abi.encode(
                token.ownerOf(_values[0]), token.ownerOf(_values[1]), token.ownerOf(_values[2])
            ),
            abi.encode(
                token.balanceOf(_fuzzedHolder(_holderSeeds[0])),
                token.balanceOf(_fuzzedHolder(_holderSeeds[1])),
                token.balanceOf(_fuzzedHolder(_holderSeeds[2]))
            )
        );
    }

    function _canonicalAddress(uint256 _index) internal view override returns (address) {
        return address(_canonicalToken(_index));
    }

    function _canonicalToken(uint256 _index) private view returns (CanonicalERC721Token) {
        return _index == 0 ? eNftA : _index == 1 ? eNftB : eNftC;
    }
}

/// @dev `UpgradeBeaconToTests` for the tokens the ERC1155Vault deploys, plus what choosing the
/// implementation means for the supply of a token.
contract TestBridgedERC1155_upgradeBeaconTo is BridgedERC1155BeaconTestBase, UpgradeBeaconToTests {
    function setUpOnEthereum()
        internal
        override(BridgedERC1155BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC1155BeaconTestBase.setUpOnEthereum();
    }

    function setUpOnTaiko()
        internal
        override(BridgedERC1155BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC1155BeaconTestBase.setUpOnTaiko();
    }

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

    function _vault() internal view override returns (address) {
        return address(tVault);
    }

    function _newImpl(uint256 _version) internal override returns (address) {
        return address(new BridgedERC1155_VersionedAs(address(tVault), _version));
    }

    function _upgradeVaultTo(address _impl) internal override {
        _upgradeVault(_impl);
    }

    function _bridgeInToken(uint256 _index) internal override returns (address token_) {
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100;
        amounts[1] = 50;
        token_ = _bridgeIn(_canonicalToken(_index), Alice, Alice, tokenIds, amounts);
        BridgedERC1155 token = BridgedERC1155(token_);

        vm.prank(Alice);
        token.safeTransferFrom(Alice, Bob, 1, 30, "");
        vm.prank(Alice);
        token.setApprovalForAll(Carol, true);
    }

    function _state(address _token) internal view override returns (bytes memory) {
        BridgedERC1155 token = BridgedERC1155(_token);
        (address srcToken, uint256 srcChainId) = token.canonical();
        return bytes.concat(
            abi.encode(token.name(), token.symbol(), token.uri(1), srcToken, srcChainId),
            abi.encode(token.owner(), token.pendingOwner(), token.paused()),
            abi.encode(
                token.balanceOf(Alice, 1),
                token.balanceOf(Alice, 2),
                token.balanceOf(Bob, 1),
                token.balanceOf(Bob, 2)
            ),
            abi.encode(
                token.isApprovedForAll(Alice, Carol),
                token.isApprovedForAll(Bob, Carol),
                _initializedVersion(_token)
            )
        );
    }

    function _mintAndBurnThroughVault(address _token) internal override {
        BridgedERC1155 token = BridgedERC1155(_token);
        CanonicalERC1155Token canonicalToken = CanonicalERC1155Token(token.srcToken());
        uint256 balance = token.balanceOf(Alice, 1);
        uint256 released = canonicalToken.balanceOf(David, 1);

        assertEq(_bridgeIn(canonicalToken, Alice, Alice, 1, 5), _token);
        assertEq(token.balanceOf(Alice, 1), balance + 5);

        _deliver(_sendToEthereum(_token, Alice, David, 1, 2));
        assertEq(canonicalToken.balanceOf(David, 1), released + 2);
        vm.chainId(taikoChainId);
        assertEq(token.balanceOf(Alice, 1), balance + 3);
        assertEq(token.balanceOf(address(tVault), 1), 0);
    }

    function _deployLegacyToken() internal override returns (address) {
        vm.chainId(taikoChainId);
        return _deployLegacyBridgedToken(eNftA, address(new BridgedERC1155(address(tVault))));
    }

    function _bridgeInFuzzed(
        uint256 _holderSeed,
        uint256 _value
    )
        internal
        override
        returns (address)
    {
        address holder = _fuzzedHolder(_holderSeed);
        return _bridgeIn(eNftA, holder, holder, _value, _fuzzedAmount(_value));
    }

    function _fuzzedHoldings(
        address _token,
        uint256[3] memory _holderSeeds,
        uint256[3] memory _values
    )
        internal
        view
        override
        returns (bytes memory)
    {
        uint256[3][3] memory balances;
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                balances[i][j] =
                    IERC1155(_token).balanceOf(_fuzzedHolder(_holderSeeds[i]), _values[j]);
            }
        }
        return abi.encode(balances);
    }

    /// @dev The amount of the token id `_value` that `_bridgeInFuzzed` bridges in.
    function _fuzzedAmount(uint256 _value) private pure returns (uint256) {
        return bound(uint256(keccak256(abi.encode(_value))), 1, type(uint96).max);
    }

    function _canonicalAddress(uint256 _index) internal view override returns (address) {
        return address(_canonicalToken(_index));
    }

    function _canonicalToken(uint256 _index) private view returns (CanonicalERC1155Token) {
        return _index == 0 ? eNftA : _index == 1 ? eNftB : eNftC;
    }
}
