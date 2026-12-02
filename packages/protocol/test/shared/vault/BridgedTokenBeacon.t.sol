// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenProxy.h.sol";

/// @dev Covers `BridgedTokenProxy` itself. The provider is a real ERC20Vault (a real ERC721Vault
/// and ERC1155Vault where the kind of token matters) and the token under test is the one the vault
/// deployed for a message delivered through real bridges. What the vaults do with such tokens is
/// covered in `ERC20Vault_bridgedTokenProxy.t.sol` and its ERC721 and ERC1155 counterparts.
contract TestBridgedTokenProxy is BridgedERC20ProxyTestBase {
    ERC721Vault private tVault721;
    ERC1155Vault private tVault1155;

    /// @dev The bridged token the Taiko vault deployed for `eTokenA`. Alice holds 100 of it.
    BridgedERC20V2 private btoken;

    function setUpOnTaiko() internal override {
        super.setUpOnTaiko();
        tVault721 = deployERC721Vault();
        tVault1155 = deployERC1155Vault();
    }

    function setUp() public override {
        super.setUp();
        btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        // Every test starts on Taiko, where the bridged token lives.
        assertEq(block.chainid, taikoChainId);
    }

    // ---------------------------------------------------------------
    // constructor
    // ---------------------------------------------------------------

    function test_constructor_InitializesTokenAndLeavesERC1967SlotsEmpty() public {
        address srcToken = randAddress();
        bytes memory data = _erc20InitData(Carol, srcToken);

        vm.recordLogs();
        BridgedERC20V2 token = BridgedERC20V2(address(new BridgedTokenProxy(address(tVault), data)));

        // The init call ran in the storage of the proxy.
        assertEq(token.owner(), Carol);
        assertEq(token.name(), "Direct");
        assertEq(token.symbol(), "DRT");
        assertEq(token.decimals(), 9);
        (address canonicalToken, uint256 canonicalChainId) = token.canonical();
        assertEq(canonicalToken, srcToken);
        assertEq(canonicalChainId, ethereumChainId);
        assertFalse(token.paused());
        assertEq(_initializedVersion(address(token)), 2);
        assertEq(token.erc20Vault(), address(tVault));

        // Nothing of ERC-1967 was written or announced.
        _assertERC1967SlotsEmpty(address(token));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertEq(logs[i].emitter, address(token));
            assertTrue(logs[i].topics[0] != keccak256("Upgraded(address)"));
            assertTrue(logs[i].topics[0] != keccak256("AdminChanged(address,address)"));
            assertTrue(logs[i].topics[0] != keccak256("BeaconUpgraded(address)"));
        }
    }

    function test_constructor_RevertWhen_VaultHasNoCode() public {
        bytes memory data = _erc20InitData(Carol, randAddress());

        // An account without code.
        vm.expectRevert();
        new BridgedTokenProxy(Carol, data);

        vm.expectRevert();
        new BridgedTokenProxy(address(0), data);
    }

    function test_constructor_RevertWhen_VaultDoesNotProvideImplementation() public {
        bytes memory data = _erc20InitData(Carol, randAddress());

        // Contracts with code but without `bridgedTokenImpl()`.
        vm.expectRevert();
        new BridgedTokenProxy(address(resolver), data);

        vm.expectRevert();
        new BridgedTokenProxy(address(tBridge), data);
    }

    function test_constructor_RevertWhen_VaultReturnsImplementationWithoutCode() public {
        bytes memory data = _erc20InitData(Carol, randAddress());

        // A delegatecall to an account without code succeeds without doing anything, which would
        // leave the token uninitialized. The real vaults cannot be built with such an
        // implementation, hence the stub.
        address provider = address(new BridgedTokenImplProviderStub(David));
        vm.expectRevert("Address: call to non-contract");
        new BridgedTokenProxy(provider, data);

        provider = address(new BridgedTokenImplProviderStub(address(0)));
        vm.expectRevert("Address: call to non-contract");
        new BridgedTokenProxy(provider, data);
    }

    function test_constructor_RevertWhen_InitRevertsWithCustomError() public {
        // The source chain must differ from the chain the token is deployed on.
        bytes memory data = abi.encodeCall(
            IBridgedERC20Initializable.init, (Carol, randAddress(), block.chainid, 9, "DRT", "Direct")
        );
        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_PARAMS.selector);
        new BridgedTokenProxy(address(tVault), data);

        // The same through the ERC721 and the ERC1155 implementations: no source token.
        data = abi.encodeCall(
            IBridgedERC721Initializable.init, (Carol, address(0), ethereumChainId, "DRT", "Direct")
        );
        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_PARAMS.selector);
        new BridgedTokenProxy(address(tVault721), data);

        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_PARAMS.selector);
        new BridgedTokenProxy(address(tVault1155), data);
    }

    function test_constructor_RevertWhen_InitRevertsWithReasonString() public {
        // In fresh storage the owner is zero, so an `onlyOwner` function reverts with a reason.
        bytes memory data = abi.encodeCall(OwnableUpgradeable.renounceOwnership, ());
        vm.expectRevert(bytes(NOT_OWNER));
        new BridgedTokenProxy(address(tVault), data);
    }

    function test_constructor_RevertWhen_DataIsEmpty() public {
        // The init call is not optional: with no data the implementation is still called, and
        // none of the real implementations accepts an empty call.
        vm.expectRevert("Address: low-level delegate call failed");
        new BridgedTokenProxy(address(tVault), "");

        vm.expectRevert("Address: low-level delegate call failed");
        new BridgedTokenProxy(address(tVault721), "");

        vm.expectRevert("Address: low-level delegate call failed");
        new BridgedTokenProxy(address(tVault1155), "");
    }

    /// @dev Pins the limit of what the constructor guarantees: it makes the call it is given, but
    /// it cannot tell whether that call initializes the token. The vaults always pass `init`.
    function test_constructor_DoesNotRequireDataToInitialize() public {
        bytes memory data = abi.encodeCall(EssentialContract.paused, ());
        BridgedERC20V2 token = BridgedERC20V2(address(new BridgedTokenProxy(address(tVault), data)));

        assertEq(_initializedVersion(address(token)), 0);
        assertEq(token.owner(), address(0));

        // Whoever comes first initializes such a token. It is not known to the vault, though.
        address srcToken = randAddress();
        vm.prank(Emma);
        token.init(Emma, srcToken, ethereumChainId, 18, "EMM", "Emma's");
        assertEq(token.owner(), Emma);
        assertEq(tVault.canonicalToBridged(ethereumChainId, srcToken), address(0));
        (, address ctokenAddr,,,) = tVault.bridgedToCanonical(address(token));
        assertEq(ctokenAddr, address(0));
    }

    // ---------------------------------------------------------------
    // ERC-1967 implementation slot, impl(), upgradeTo, upgradeToAndCall
    // ---------------------------------------------------------------

    function test_impl_ReturnsZeroAndERC1967SlotsStayEmpty() public {
        _assertIsBridgedTokenProxy(address(btoken), address(tVault));

        // Using the token does not change that...
        vm.prank(Alice);
        btoken.transfer(Bob, 1 ether);
        vm.prank(deployer);
        btoken.pause();
        vm.prank(deployer);
        btoken.unpause();
        _assertERC1967SlotsEmpty(address(btoken));

        // ...and neither does switching its implementation.
        _upgradeVault(address(new BridgedERC20V2_Versioned(address(tVault))));
        assertEq(IVersioned(address(btoken)).version(), 3);
        _assertERC1967SlotsEmpty(address(btoken));
    }

    function test_upgradeTo_RevertWhen_CalledOnTokenEvenByItsOwner() public {
        address newImpl = address(new BridgedERC20V2_Versioned(address(tVault)));
        assertEq(btoken.owner(), deployer);

        // The owner of the token, who could upgrade a UUPS token...
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeTo(newImpl);

        // ...the vault the token belongs to, the bridge and a stranger.
        address[3] memory callers = [address(tVault), address(tBridge), Carol];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
            btoken.upgradeTo(newImpl);
        }

        // Not even to the implementation it already runs.
        address currentImpl = tVault.bridgedTokenImpl();
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeTo(currentImpl);

        _assertERC1967SlotsEmpty(address(btoken));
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

        // `upgradeToAndCall` is payable: the Ether does not get stuck in the token either.
        vm.deal(deployer, 1 ether);
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall{ value: 1 ether }(newImpl, "");

        vm.prank(Carol);
        vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
        btoken.upgradeToAndCall(newImpl, "");

        assertEq(address(btoken).balance, 0);
        _assertERC1967SlotsEmpty(address(btoken));
    }

    function test_proxiableUUID_RevertWhen_CalledThroughToken() public {
        vm.expectRevert("UUPSUpgradeable: must not be called through delegatecall");
        btoken.proxiableUUID();
    }

    /// @dev Nobody can attach a token to an implementation of its own, whoever they are and
    /// whatever implementation they name.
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

        _assertERC1967SlotsEmpty(address(btoken));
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

        // Calldata too short to hold a selector is forwarded as well.
        (success,) = address(btoken).call(hex"de");
        assertFalse(success);
    }

    /// @dev The proxy has no function of its own, not even the one it calls on its vault: a call
    /// to `bridgedTokenImpl()` on the token goes to the implementation like any other.
    function test_fallback_BridgedTokenImplIsNotAnsweredByProxy() public {
        // The real implementations do not have such a function.
        vm.expectRevert();
        IBridgedTokenImplProvider(address(btoken)).bridgedTokenImpl();

        // Under an implementation that has it, the token answers with what the implementation
        // returns, not with the implementation the vault provides.
        BridgedERC20V2_WithBridgedTokenImpl impl =
            new BridgedERC20V2_WithBridgedTokenImpl(address(tVault));
        _upgradeVault(address(impl));

        assertEq(tVault.bridgedTokenImpl(), address(impl));
        assertEq(
            IBridgedTokenImplProvider(address(btoken)).bridgedTokenImpl(), impl.bridgedTokenImpl()
        );
        assertEq(IBridgedTokenImplProvider(address(btoken)).bridgedTokenImpl(), address(0xC0FFEE));
    }

    /// @dev Under an implementation that echoes what it is called with, every call to the token,
    /// whatever its selector, length and value, reaches the implementation unchanged and runs in
    /// the context of the token. No calldata is answered or altered by the proxy.
    function testFuzz_fallback_ForwardsEveryCallUnchanged(
        address _caller,
        uint96 _value,
        bytes calldata _data
    )
        public
    {
        assumeNotForgeAddress(_caller);
        assumeNotPrecompile(_caller);
        vm.assume(_caller != address(btoken));

        _upgradeVault(address(new EchoImplementation()));

        vm.deal(_caller, _value);
        vm.prank(_caller);
        (bool success, bytes memory returned) = address(btoken).call{ value: _value }(_data);

        assertTrue(success);
        (address sender, uint256 value, address self, bytes memory data) =
            abi.decode(returned, (address, uint256, address, bytes));
        assertEq(sender, _caller);
        assertEq(value, _value);
        assertEq(self, address(btoken));
        assertEq(data, _data);
        assertEq(address(btoken).balance, _value);
    }

    function test_fallback_ReadsImplementationFromVaultOnEveryCall() public {
        address originalImpl = tVault.bridgedTokenImpl();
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

    function test_fallback_AsksVaultOncePerCall() public {
        vm.expectCall(
            address(tVault), abi.encodeCall(IBridgedTokenImplProvider.bridgedTokenImpl, ()), 3
        );
        btoken.name();
        btoken.totalSupply();
        vm.prank(Alice);
        btoken.transfer(Bob, 1 ether);
    }

    /// @dev Pausing the vault stops bridging. It does not stop the tokens: the vault keeps
    /// providing the implementation.
    function test_fallback_KeepsWorkingWhileVaultIsPaused() public {
        vm.prank(deployer);
        tVault.pause();
        assertTrue(tVault.paused());

        assertFalse(btoken.paused());
        vm.prank(Alice);
        btoken.transfer(Bob, 40 ether);
        assertEq(btoken.balanceOf(Bob), 40 ether);
        assertEq(btoken.balanceOf(Alice), 60 ether);
    }

    /// @dev What reading the implementation from the vault costs on top of an ERC-1967 proxy that
    /// runs the same implementation: one call to the vault proxy, which delegates to the vault
    /// implementation. Measured with every account already accessed in the transaction; a first
    /// access adds the cold surcharges of the vault proxy, its implementation slot and the vault
    /// implementation (2600 + 2100 + 2600 gas).
    function test_fallback_GasOverheadOverERC1967Proxy() public {
        BridgedERC20V2 legacy = BridgedERC20V2(
            address(
                new ERC1967Proxy(
                    tVault.bridgedTokenImpl(), _erc20InitData(deployer, address(eTokenB))
                )
            )
        );
        vm.prank(address(tVault));
        legacy.mint(Alice, 100 ether);

        // Warm up every account and slot both transfers touch.
        vm.startPrank(Alice);
        btoken.transfer(Bob, 1 ether);
        legacy.transfer(Bob, 1 ether);

        btoken.transfer(Bob, 1 ether);
        uint256 gasBridgedTokenProxy = vm.lastCallGas().gasTotalUsed;
        legacy.transfer(Bob, 1 ether);
        uint256 gasERC1967Proxy = vm.lastCallGas().gasTotalUsed;
        vm.stopPrank();

        console2.log("transfer through BridgedTokenProxy:", gasBridgedTokenProxy);
        console2.log("transfer through ERC1967Proxy:     ", gasERC1967Proxy);

        assertGt(gasBridgedTokenProxy, gasERC1967Proxy);
        assertLt(gasBridgedTokenProxy - gasERC1967Proxy, 5000);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _erc20InitData(address _owner, address _srcToken) private view returns (bytes memory) {
        return abi.encodeCall(
            IBridgedERC20Initializable.init,
            (_owner, _srcToken, ethereumChainId, 9, "DRT", "Direct")
        );
    }
}
