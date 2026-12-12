// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../CommonTest.sol";

contract TestBridgedERC20V2 is CommonTest {
    address private vault = randAddress();

    function setUpOnEthereum() internal override {
        register("erc20_vault", vault);
    }

    function test_20Vault_migration__change_migration_status() public {
        vm.startPrank(deployer);
        BridgedERC20V2 btoken = deployBridgedToken(vault, "FOO");
        vm.stopPrank();

        vm.expectRevert();
        btoken.changeMigrationStatus(Emma, false);

        vm.startPrank(vault);
        btoken.changeMigrationStatus(Frank, false);
        btoken.changeMigrationStatus(address(0), false);
        btoken.changeMigrationStatus(address(0), true);
        btoken.changeMigrationStatus(Frank, true);
        vm.expectRevert();
        btoken.changeMigrationStatus(Frank, true);

        vm.stopPrank();
    }

    function test_20Vault_migration___only_vault_can_min__but_cannot_burn_when_migration_off()
        public
    {
        vm.startPrank(deployer);
        BridgedERC20V2 btoken = deployBridgedToken(vault, "BAR");
        vm.stopPrank();

        // only erc20_vault can brun and mint
        vm.prank(vault);
        btoken.mint(Bob, 1000);

        // Vault cannot burn only if it owns the tokens
        vm.expectRevert();
        vm.prank(Bob);
        btoken.burn(600);

        assertEq(btoken.balanceOf(Bob), 1000);

        // Owner can burn/mint
        vm.prank(deployer);
        btoken.mint(Bob, 1000);
    }

    function test_20Vault_migration__old_to_new() public {
        vm.startPrank(deployer);
        BridgedERC20V2 oldToken = deployBridgedToken(vault, "OLD");
        BridgedERC20V2 newToken = deployBridgedToken(vault, "NEW");
        vm.stopPrank();

        vm.startPrank(vault);
        oldToken.mint(Bob, 100);
        newToken.mint(Bob, 200);

        oldToken.changeMigrationStatus(address(newToken), false);
        newToken.changeMigrationStatus(address(oldToken), true);
        vm.stopPrank();

        // Testing oldToken
        // 1. minting is not possible for Bob, owner, or vault
        vm.prank(Bob);
        vm.expectRevert();
        oldToken.mint(Bob, 10);

        vm.prank(deployer);
        vm.expectRevert();
        oldToken.mint(Bob, 10);

        vm.prank(vault);
        vm.expectRevert();
        oldToken.mint(Bob, 10);

        // but can be done by the token owner - if migrating out phase
        vm.prank(Bob);
        oldToken.burn(10);
        assertEq(oldToken.balanceOf(Bob), 90);
        assertEq(newToken.balanceOf(Bob), 210);

        // Testing newToken
        // 1. Nobody can mint except the vault
        vm.prank(Bob);
        vm.expectRevert();
        newToken.mint(Bob, 10);

        vm.prank(deployer);
        newToken.mint(Bob, 10);

        vm.prank(vault);
        newToken.mint(Bob, 15);
        assertEq(newToken.balanceOf(Bob), 235);

        // Vault can only burn if it owns the tokens
        vm.prank(vault);
        vm.expectRevert();
        newToken.burn(25);
        assertEq(newToken.balanceOf(Bob), 235);

        // Imitate current bridge-back operation, as Bob gave approval (for bridging back) and then
        // ERC20Vault does the "transfer and burn"
        vm.prank(Bob);
        newToken.approve(vault, 25);

        // Following the "transfer and burn" pattern
        vm.prank(vault);
        require(newToken.transferFrom(Bob, vault, 25), "Transfer failed");

        vm.prank(vault);
        newToken.burn(25);

        assertEq(newToken.balanceOf(Bob), 210);
    }

    // ---------------------------------------------------------------
    // init / init2
    // ---------------------------------------------------------------

    function test_init_RevertWhen_ProxyUpgradedFromV1() public {
        vm.startPrank(deployer);
        BridgedERC20 v1 =
            deployBridgedERC20(vault, randAddress(), taikoChainId, 11, "OLD", "Old Token");
        // Upgrade without a call, leaving the proxy at initializer version 1.
        v1.upgradeTo(address(new BridgedERC20V2(vault, true)));
        vm.stopPrank();
        BridgedERC20V2 btoken = BridgedERC20V2(address(v1));
        assertEq(_initializedVersion(address(btoken)), 1);

        // `init` is reserved for new proxies; an upgraded proxy keeps its owner and settings.
        address stranger = randAddress();
        address otherSrcToken = randAddress();
        vm.prank(stranger);
        vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
        btoken.init(stranger, otherSrcToken, taikoChainId, 18, "NEW", "New Token");

        assertEq(btoken.owner(), deployer);
        assertEq(btoken.name(), "Old Token");
        assertEq(_initializedVersion(address(btoken)), 1);

        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        btoken.mint(stranger, 1 ether);

        // `init2` remains the path to version 2.
        btoken.init2();
        assertEq(_initializedVersion(address(btoken)), 2);
        assertEq(btoken.DOMAIN_SEPARATOR(), _domainSeparator(address(btoken), "Old Token"));
        assertEq(btoken.owner(), deployer);
    }

    function test_init2_UpgradesV1ProxyAndLocksInitializers() public {
        address srcToken = randAddress();
        vm.startPrank(deployer);
        BridgedERC20 v1 = deployBridgedERC20(vault, srcToken, taikoChainId, 11, "OLD", "Old Token");
        BridgedERC20V2 v2Impl = new BridgedERC20V2(vault, true);
        vm.stopPrank();

        vm.prank(vault);
        v1.mint(Bob, 1000);

        vm.prank(deployer);
        v1.upgradeToAndCall(address(v2Impl), abi.encodeCall(BridgedERC20V2.init2, ()));
        BridgedERC20V2 btoken = BridgedERC20V2(address(v1));

        // V1 state is kept and the EIP-712 domain now uses the token name.
        assertEq(btoken.impl(), address(v2Impl));
        assertEq(_initializedVersion(address(btoken)), 2);
        assertEq(btoken.owner(), deployer);
        assertEq(btoken.name(), "Old Token");
        assertEq(btoken.symbol(), "OLD");
        assertEq(btoken.decimals(), 11);
        (address canonicalToken, uint256 canonicalChainId) = btoken.canonical();
        assertEq(canonicalToken, srcToken);
        assertEq(canonicalChainId, taikoChainId);
        assertEq(btoken.balanceOf(Bob), 1000);
        assertEq(btoken.totalSupply(), 1000);
        assertEq(btoken.DOMAIN_SEPARATOR(), _domainSeparator(address(btoken), "Old Token"));

        // Neither initializer can run again, not even for the owner.
        address otherSrcToken = randAddress();
        vm.prank(deployer);
        vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
        btoken.init(Emma, otherSrcToken, taikoChainId, 18, "NEW", "New Token");

        vm.prank(deployer);
        vm.expectRevert("Initializable: contract is already initialized");
        btoken.init2();

        assertEq(btoken.owner(), deployer);
    }

    function test_init_RevertWhen_FreshV2ProxyAlreadyInitialized() public {
        vm.startPrank(deployer);
        // The helper runs `init` inside the proxy constructor, at version 0.
        BridgedERC20V2 btoken = deployBridgedToken(vault, "FOO");
        vm.stopPrank();

        assertEq(_initializedVersion(address(btoken)), 2);
        assertEq(btoken.owner(), deployer);
        assertEq(btoken.DOMAIN_SEPARATOR(), _domainSeparator(address(btoken), "FOO"));

        address otherSrcToken = randAddress();
        vm.prank(deployer);
        vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
        btoken.init(Emma, otherSrcToken, taikoChainId, 18, "BAR", "BAR");

        vm.expectRevert("Initializable: contract is already initialized");
        btoken.init2();
    }

    /// @dev Reads OZ `Initializable._initialized` (slot 0, offset 0; see BridgedERC20V2_Layout).
    function _initializedVersion(address _proxy) internal view returns (uint8) {
        return uint8(uint256(vm.load(_proxy, bytes32(0))));
    }

    /// @dev The EIP-712 domain separator the token is expected to use, with version "1".
    function _domainSeparator(
        address _token,
        string memory _name
    )
        internal
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256(bytes(_name)),
                keccak256("1"),
                block.chainid,
                _token
            )
        );
    }

    function deployBridgedToken(
        address erc20Vault,
        bytes32 name
    )
        internal
        returns (BridgedERC20V2)
    {
        address srcToken = randAddress();
        uint8 srcDecimals = 11;
        string memory _name = bytes32ToString(name);
        return BridgedERC20V2(
            deploy({
                name: name,
                impl: address(new BridgedERC20V2(erc20Vault, true)),
                data: abi.encodeCall(
                    BridgedERC20V2.init,
                    (deployer, srcToken, taikoChainId, srcDecimals, _name, _name)
                )
            })
        );
    }
}
