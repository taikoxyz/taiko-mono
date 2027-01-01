// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";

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
    // upgradeTo, upgradeToAndCall
    // ---------------------------------------------------------------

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
    // fallback
    // ---------------------------------------------------------------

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

        assertGt(gasBeaconProxy, gasERC1967Proxy);
        assertLt(gasBeaconProxy - gasERC1967Proxy, 5000);
    }
}
