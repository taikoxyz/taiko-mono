// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";

/// @dev Covers what a bridged token is as a proxy: an OpenZeppelin `BeaconProxy` whose beacon is
/// the vault that deployed it. The token under test is the one a real ERC20Vault deployed for a
/// message delivered through real bridges. What the vaults do with such tokens is covered in
/// `ERC20Vault_bridgedTokenBeacon.t.sol` and its ERC721 and ERC1155 counterparts.
contract TestBridgedTokenBeacon is BridgedERC20BeaconTestBase {
    /// @dev The bridged token the Taiko vault deployed for `eTokenA`. Alice holds 100 of it.
    BridgedERC20V2 private btoken;

    function setUp() public override {
        super.setUp();
        btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        // Every test starts on Taiko, where the bridged token lives.
        assertEq(block.chainid, taikoChainId);
    }

    // ---------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------

    function test_deployment_TokenIsBeaconProxyFollowingVault() public {
        IBridge.Message memory message = _sendToTaiko(eTokenB, Bob, Bob, 1_000_000);
        vm.chainId(taikoChainId);
        address expectedToken = _nextCreateAddress(address(tVault));

        vm.recordLogs();
        vm.prank(Bob);
        tBridge.processMessage(message, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();

        address token = tVault.canonicalToBridged(ethereumChainId, address(eTokenB));
        assertEq(token, expectedToken);
        _assertIsBeaconProxyOf(token, address(tVault));

        // The token announced its beacon, once, and never an implementation or an admin.
        uint256 beaconUpgraded;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != token) continue;
            bytes32 topic0 = logs[i].topics[0];
            assertTrue(topic0 != IERC1967.Upgraded.selector, "Upgraded emitted");
            assertTrue(topic0 != IERC1967.AdminChanged.selector, "AdminChanged emitted");
            if (topic0 == IERC1967.BeaconUpgraded.selector) {
                ++beaconUpgraded;
                assertEq(logs[i].topics[1], bytes32(uint256(uint160(address(tVault)))));
            }
        }
        assertEq(beaconUpgraded, 1, "BeaconUpgraded not emitted exactly once");

        // The vault itself is an ERC-1967 proxy with its own implementation, which is not the
        // implementation it provides to its tokens as their beacon.
        assertEq(_implementationSlot(address(tVault)), tVault.impl());
        assertTrue(tVault.impl() != tVault.implementation());
    }

    // ---------------------------------------------------------------
    // ERC-1967 slots, impl(), upgradeTo, upgradeToAndCall
    // ---------------------------------------------------------------

    function test_impl_ReturnsZeroAndImplementationSlotStaysEmpty() public {
        _assertIsBeaconProxyOf(address(btoken), address(tVault));

        // Using the token does not change that...
        vm.prank(Alice);
        assertTrue(btoken.transfer(Bob, 1 ether));
        vm.prank(deployer);
        btoken.pause();
        vm.prank(deployer);
        btoken.unpause();
        _assertIsBeaconProxyOf(address(btoken), address(tVault));

        // ...and neither does switching its implementation.
        _upgradeVault(address(new BridgedERC20V2_Versioned(address(tVault))));
        assertEq(IVersioned(address(btoken)).version(), 3);
        _assertIsBeaconProxyOf(address(btoken), address(tVault));
    }

    function test_upgradeTo_RevertWhen_CalledOnTokenEvenByItsOwner() public {
        address newImpl = address(new BridgedERC20V2_Versioned(address(tVault)));
        assertEq(btoken.owner(), deployer);

        // The owner of the token, who could upgrade a UUPS token...
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeTo(newImpl);

        // ...the vault the token follows, the bridge and a stranger.
        address[3] memory callers = [address(tVault), address(tBridge), Carol];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
            btoken.upgradeTo(newImpl);
        }

        // Not even to the implementation it already runs.
        address currentImpl = tVault.implementation();
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeTo(currentImpl);

        _assertIsBeaconProxyOf(address(btoken), address(tVault));
        vm.expectRevert();
        IVersioned(address(btoken)).version();
    }

    function test_upgradeToAndCall_RevertWhen_CalledOnTokenEvenByItsOwner() public {
        address newImpl = address(new BridgedERC20V2_Versioned(address(tVault)));

        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall(newImpl, "");

        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall(newImpl, abi.encodeCall(IVersioned.version, ()));

        // `upgradeToAndCall` is payable: no Ether gets stuck in the token either.
        vm.deal(deployer, 1 ether);
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall{ value: 1 ether }(newImpl, "");

        vm.prank(Carol);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall(newImpl, "");

        assertEq(address(btoken).balance, 0);
        _assertIsBeaconProxyOf(address(btoken), address(tVault));
    }

    function test_proxiableUUID_RevertWhen_CalledThroughToken() public {
        vm.expectRevert("UUPSUpgradeable: must not be called through delegatecall");
        btoken.proxiableUUID();
    }

    /// @dev Nobody can give a token an implementation of its own, whoever they are and whatever
    /// implementation they name. What the owner of a token can do instead, pointing it at another
    /// beacon, is covered in `BridgedTokenBeacon_upgradeBeaconTo.t.sol`.
    function testFuzz_upgradeTo_RevertWhen_CalledOnToken(
        address _caller,
        address _newImpl,
        bytes calldata _data
    )
        public
    {
        assumeNotForgeAddress(_caller);

        vm.prank(_caller);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeTo(_newImpl);

        vm.prank(_caller);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall(_newImpl, _data);

        _assertIsBeaconProxyOf(address(btoken), address(tVault));
    }

    // ---------------------------------------------------------------
    // receive / fallback
    // ---------------------------------------------------------------

    function test_receive_RevertWhen_EtherSentToToken() public {
        vm.deal(Alice, 3 ether);
        vm.startPrank(Alice);

        // A plain transfer is forwarded to the implementation, which does not accept it.
        (bool success,) = address(btoken).call{ value: 1 ether }("");
        assertFalse(success);

        // Neither do its non-payable functions, known or unknown.
        (success,) =
            address(btoken).call{ value: 1 ether }(abi.encodeCall(btoken.transfer, (Bob, 1 ether)));
        assertFalse(success);

        (success,) = address(btoken).call{ value: 1 ether }(hex"deadbeef");
        assertFalse(success);
        vm.stopPrank();

        assertEq(address(btoken).balance, 0);
        assertEq(Alice.balance, 3 ether);
        assertEq(btoken.balanceOf(Alice), 100 ether);
    }

    function test_fallback_RevertWhen_SelectorUnknownToImplementation() public {
        (bool success, bytes memory returned) = address(btoken).call(hex"deadbeef");
        assertFalse(success);
        assertEq(returned.length, 0);

        // The token has no function of its own, not even the one it calls on its beacon: a call
        // to `implementation()` goes to the implementation, which does not have it.
        vm.expectRevert();
        IBeacon(address(btoken)).implementation();
    }

    function test_fallback_ReadsImplementationFromVaultOnEveryCall() public {
        address originalImpl = tVault.implementation();
        address versionedImpl = address(new BridgedERC20V2_Versioned(address(tVault)));

        vm.expectRevert();
        IVersioned(address(btoken)).version();

        // Nothing is cached in the token: the call right after the vault upgrade runs the new
        // implementation...
        _upgradeVault(versionedImpl);
        assertEq(IVersioned(address(btoken)).version(), 3);

        // ...and the call right after the next vault upgrade runs the original one again.
        _upgradeVault(originalImpl);
        vm.expectRevert();
        IVersioned(address(btoken)).version();

        _upgradeVault(versionedImpl);
        assertEq(IVersioned(address(btoken)).version(), 3);
        assertEq(btoken.balanceOf(Alice), 100 ether);
    }

    /// @dev Pausing the vault stops bridging. It does not stop the tokens: the vault keeps
    /// providing the implementation.
    function test_fallback_KeepsWorkingWhileVaultIsPaused() public {
        vm.prank(deployer);
        tVault.pause();
        assertTrue(tVault.paused());

        assertFalse(btoken.paused());
        vm.prank(Alice);
        assertTrue(btoken.transfer(Bob, 40 ether));
        assertEq(btoken.balanceOf(Bob), 40 ether);
        assertEq(btoken.balanceOf(Alice), 60 ether);
    }

    /// @dev What following the vault costs per call on top of an ERC-1967 proxy that runs the same
    /// implementation: one call to the vault proxy, which delegates to the vault implementation.
    /// Measured with every account and slot already accessed in the transaction. The first call
    /// of a transaction also pays the cold surcharges of the vault proxy (2600 gas), of its
    /// implementation slot (2100) and of the vault implementation (2600).
    function test_fallback_GasOverheadOverERC1967Proxy() public {
        BridgedERC20V2 legacy = BridgedERC20V2(
            address(
                new ERC1967Proxy(
                    tVault.implementation(),
                    abi.encodeCall(
                        IBridgedERC20Initializable.init,
                        (deployer, address(eTokenB), ethereumChainId, 6, "TKB", "Token B")
                    )
                )
            )
        );
        vm.prank(address(tVault));
        legacy.mint(Alice, 100 ether);

        // Warm up every account and slot both transfers touch.
        vm.startPrank(Alice);
        assertTrue(btoken.transfer(Bob, 1 ether));
        assertTrue(legacy.transfer(Bob, 1 ether));

        assertTrue(btoken.transfer(Bob, 1 ether));
        uint256 gasBeaconProxy = vm.lastCallGas().gasTotalUsed;
        assertTrue(legacy.transfer(Bob, 1 ether));
        uint256 gasERC1967Proxy = vm.lastCallGas().gasTotalUsed;
        vm.stopPrank();

        console2.log("transfer through BeaconProxy: ", gasBeaconProxy);
        console2.log("transfer through ERC1967Proxy:", gasERC1967Proxy);

        assertGt(gasBeaconProxy, gasERC1967Proxy);
        assertLt(gasBeaconProxy - gasERC1967Proxy, 5000);
    }
}
