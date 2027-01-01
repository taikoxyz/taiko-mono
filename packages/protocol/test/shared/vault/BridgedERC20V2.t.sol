// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../CommonTest.sol";

contract TestBridgedERC20V2 is CommonTest {
    address private vault = randAddress();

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

        // The vault can mint
        vm.prank(vault);
        btoken.mint(Bob, 1000);

        // A holder can neither mint nor burn while no migration is on
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        vm.prank(Bob);
        btoken.mint(Bob, 1000);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        vm.prank(Bob);
        btoken.burn(600);

        assertEq(btoken.balanceOf(Bob), 1000);

        // The owner can mint
        vm.prank(deployer);
        btoken.mint(Bob, 1000);
    }

    function test_20Vault_migration__mint_and_burn_of_new_token() public {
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

        // Nobody can mint except the vault and the owner
        vm.prank(Bob);
        vm.expectRevert();
        newToken.mint(Bob, 10);

        vm.prank(deployer);
        newToken.mint(Bob, 10);

        vm.prank(vault);
        newToken.mint(Bob, 15);
        assertEq(newToken.balanceOf(Bob), 225);

        // Vault can only burn if it owns the tokens
        vm.prank(vault);
        vm.expectRevert();
        newToken.burn(25);
        assertEq(newToken.balanceOf(Bob), 225);
    }

    // ---------------------------------------------------------------
    // init / init2
    // ---------------------------------------------------------------

    function test_init2_UpgradesV1ProxyAndLocksInitializers() public {
        address srcToken = randAddress();
        vm.startPrank(deployer);
        BridgedERC20 v1 = deployBridgedERC20(vault, srcToken, taikoChainId, 11, "OLD", "Old Token");
        BridgedERC20V2 v2Impl = new BridgedERC20V2(vault);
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
                impl: address(new BridgedERC20V2(erc20Vault)),
                data: abi.encodeCall(
                    BridgedERC20V2.init,
                    (deployer, srcToken, taikoChainId, srcDecimals, _name, _name)
                )
            })
        );
    }
}
