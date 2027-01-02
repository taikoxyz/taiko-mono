// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";

/// @dev Covers the ERC1155Vault as the beacon of the bridged tokens it deploys: how it
/// deploys a token, and that upgrading the vault switches the implementation of all its beacon
/// proxy tokens at once while every token keeps its own state and owner. What does not depend on the
/// kind of token is covered by the ERC20Vault and ERC721Vault suites.
/// @dev Tokens move through two real vaults and two real bridges, see `BridgedTokenBeaconTestBase`.
contract TestERC1155Vault_bridgedTokenBeacon is BridgedERC1155BeaconTestBase {
    // ---------------------------------------------------------------
    // implementation
    // ---------------------------------------------------------------

    function test_implementation_ReturnsConstructorArgument() public {
        vm.chainId(taikoChainId);

        // On an implementation...
        address tokenImpl = address(new BridgedERC1155(address(tVault)));
        ERC1155Vault vaultImpl = new ERC1155Vault(address(resolver), tokenImpl);
        assertEq(vaultImpl.implementation(), tokenImpl);

        // ...and through the proxy, where it is the bridged token implementation the vault was
        // deployed with, bound to the vault proxy. It is not the implementation of the vault.
        address current = tVault.implementation();
        assertEq(ERC1155Vault(tVault.impl()).implementation(), current);
        assertEq(BridgedERC1155(current).erc1155Vault(), address(tVault));
        assertTrue(current != tVault.impl());
        assertTrue(current != tokenImpl);

        // It follows the vault's own implementation.
        vm.prank(deployer);
        tVault.upgradeTo(address(vaultImpl));
        assertEq(tVault.implementation(), tokenImpl);
        assertEq(tVault.impl(), address(vaultImpl));
    }

    // ---------------------------------------------------------------
    // onMessageInvocation: deployment of a bridged token
    // ---------------------------------------------------------------

    function test_onMessageInvocation_DeploysBridgedTokenAsBeaconProxy() public {
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 7;
        tokenIds[1] = 8;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 30;
        amounts[1] = 4;
        IBridge.Message memory message = _sendToTaiko(eNftB, Alice, Bob, tokenIds, amounts);
        bytes32 msgHash = eBridge.hashMessage(message);

        vm.chainId(taikoChainId);
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eNftB)), address(0));
        // The vault deploys the token with CREATE, so its address is known in advance.
        address expectedToken = _nextCreateAddress(address(tVault));
        uint256 vaultNonce = vm.getNonce(address(tVault));

        vm.expectEmit();
        emit IERC1967.BeaconUpgraded(address(tVault));
        vm.expectEmit();
        emit BaseNFTVault.BridgedTokenDeployed(
            ethereumChainId, address(eNftB), expectedToken, "MTB", "Collection B"
        );
        vm.expectEmit();
        emit BaseNFTVault.TokenReceived(
            msgHash, Alice, Bob, ethereumChainId, address(eNftB), expectedToken, tokenIds, amounts
        );
        vm.prank(Bob);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.DONE);

        // The vault knows the token in both directions.
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eNftB)), expectedToken);
        (
            uint64 ctokenChainId,
            address ctokenAddr,
            string memory ctokenSymbol,
            string memory ctokenName
        ) = tVault.bridgedToCanonical(expectedToken);
        assertEq(ctokenChainId, ethereumChainId);
        assertEq(ctokenAddr, address(eNftB));
        assertEq(ctokenSymbol, "MTB");
        assertEq(ctokenName, "Collection B");
        assertEq(vm.getNonce(address(tVault)), vaultNonce + 1);

        // The token is a beacon proxy that follows the vault and it is initialized.
        _assertIsBeaconProxyOf(expectedToken, address(tVault));
        BridgedERC1155 btoken = BridgedERC1155(expectedToken);
        assertEq(btoken.name(), "Collection B");
        assertEq(btoken.symbol(), "MTB");
        (address canonicalToken, uint256 canonicalChainId) = btoken.canonical();
        assertEq(canonicalToken, address(eNftB));
        assertEq(canonicalChainId, ethereumChainId);
        assertEq(btoken.erc1155Vault(), address(tVault));
        assertEq(btoken.balanceOf(Bob, 7), 30);
        assertEq(btoken.balanceOf(Bob, 8), 4);
        assertFalse(btoken.paused());
        assertEq(_initializedVersion(expectedToken), 1);

        // Its owner is the owner the vault has at that moment.
        assertEq(btoken.owner(), tVault.owner());
        assertEq(btoken.owner(), deployer);
        assertEq(btoken.pendingOwner(), address(0));

        // Neither its owner, nor the vault, nor a stranger can initialize it a second time.
        address[3] memory callers = [deployer, address(tVault), Emma];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(ALREADY_INITIALIZED));
            btoken.init(Emma, address(eNftC), ethereumChainId, "EMM", "Emma's");
        }
        assertEq(btoken.owner(), deployer);
        assertEq(btoken.name(), "Collection B");

        // A second message for the same collection mints the same token.
        assertEq(_bridgeIn(eNftB, Alice, Carol, 7, 5), expectedToken);
        assertEq(vm.getNonce(address(tVault)), vaultNonce + 1);
        assertEq(btoken.balanceOf(Carol, 7), 5);
        assertEq(btoken.balanceOf(Bob, 7), 30);
    }

    function test_onMessageRecalled_RemintsBurnedBeaconProxyTokens() public {
        uint256 id = type(uint256).max;
        uint256 amount = type(uint96).max;
        uint256 burned = amount - 60;
        BridgedERC1155 btoken = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, id, amount));

        // Alice sends part of her tokens back: they are burned on Taiko.
        IBridge.Message memory sent = _sendToEthereum(address(btoken), Alice, Alice, id, burned);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(btoken.balanceOf(Alice, id), 60);
        assertEq(btoken.balanceOf(address(tVault), id), 0);

        // The delivery fails for good on Ethereum, so the canonical tokens stay in the vault...
        _failDelivery(sent, eVault);
        assertEq(eNftA.balanceOf(address(eVault), id), amount);
        assertEq(eNftA.balanceOf(Alice, id), 0);

        // ...and the recall mints the burned tokens back to their sender on Taiko.
        vm.expectEmit();
        emit BaseNFTVault.TokenReleased(
            msgHash, Alice, address(eNftA), address(btoken), _toArray(id), _toArray(burned)
        );
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(btoken.balanceOf(Alice, id), amount);

        _deliver(_sendToEthereum(address(btoken), Alice, David, id, amount));
        assertEq(eNftA.balanceOf(David, id), amount);
    }

    // ---------------------------------------------------------------
    // upgradeTo: one vault upgrade switches every beacon proxy token
    // ---------------------------------------------------------------

    function test_upgradeTo_SwitchesImplementationOfAllBridgedTokensAtOnce() public {
        (BridgedERC1155 a, BridgedERC1155 b) = _deployTwoTokensWithState();
        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);

        // The snapshots cover what `_deployTwoTokensWithState` set up.
        assertEq(a.balanceOf(Alice, 1), 70);
        assertEq(a.balanceOf(Alice, 2), 50);
        assertEq(a.balanceOf(Bob, 1), 30);
        assertTrue(a.isApprovedForAll(Alice, Carol));
        assertFalse(a.isApprovedForAll(Bob, Carol));
        assertEq(a.owner(), Emma);
        assertEq(b.balanceOf(Bob, 1), 10);
        assertEq(b.balanceOf(Bob, 2), 15);
        assertEq(b.balanceOf(Alice, 2), 5);
        assertTrue(b.isApprovedForAll(Bob, Carol));
        assertEq(b.pendingOwner(), Frank);
        assertTrue(b.paused());

        address newTokenImpl = address(new BridgedERC1155_VersionedAs(address(tVault), 2));
        address newVaultImpl = address(new ERC1155Vault(address(resolver), newTokenImpl));
        vm.expectRevert();
        IVersioned(address(a)).version();
        vm.expectRevert();
        IVersioned(address(b)).version();

        // Owning a token gives no power over the vault.
        vm.prank(Emma);
        vm.expectRevert(bytes(NOT_OWNER));
        tVault.upgradeTo(newVaultImpl);
        vm.prank(Emma);
        vm.expectRevert(bytes(NOT_OWNER));
        tVault.upgradeToAndCall(newVaultImpl, "");

        // A single transaction of the vault owner, which touches none of the tokens.
        vm.record();
        vm.prank(deployer);
        tVault.upgradeTo(newVaultImpl);

        assertEq(tVault.implementation(), newTokenImpl);
        _assertNoStorageWrites(address(a));
        _assertNoStorageWrites(address(b));
        assertEq(IVersioned(address(a)).version(), 2);
        assertEq(IVersioned(address(b)).version(), 2);
        _assertIsBeaconProxyOf(address(a), address(tVault));
        _assertIsBeaconProxyOf(address(b), address(tVault));

        // Every piece of per-token state survived.
        assertEq(_state(a), stateA, "state of A changed");
        assertEq(_state(b), stateB, "state of B changed");

        // And it is still live state under the new implementation. Operator approvals:
        vm.prank(Carol);
        a.safeTransferFrom(Alice, Carol, 1, 20, "");
        assertEq(a.balanceOf(Carol, 1), 20);
        assertEq(a.balanceOf(Alice, 1), 50);
        vm.prank(Carol);
        vm.expectRevert("ERC1155: caller is not token owner or approved");
        a.safeTransferFrom(Bob, Carol, 1, 1, "");

        // B is still paused, until its owner unpauses it, and its pending owner can still accept.
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        b.safeTransferFrom(Bob, Alice, 1, 1, "");
        vm.prank(deployer);
        b.unpause();
        vm.prank(Carol);
        b.safeTransferFrom(Bob, Carol, 1, 4, "");
        assertEq(b.balanceOf(Carol, 1), 4);
        assertEq(b.balanceOf(Bob, 1), 6);
        vm.prank(Frank);
        b.acceptOwnership();
        assertEq(b.owner(), Frank);

        // A still obeys its own owner only.
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        a.pause();
        vm.prank(Emma);
        a.pause();
        vm.prank(Emma);
        a.unpause();

        // The vault keeps minting and burning a token that switched.
        assertEq(_bridgeIn(eNftA, Alice, Alice, 1, 5), address(a));
        assertEq(a.balanceOf(Alice, 1), 55);
        _deliver(_sendToEthereum(address(a), Alice, David, 2, 50));
        assertEq(eNftA.balanceOf(David, 2), 50);
        vm.chainId(taikoChainId);
        assertEq(a.balanceOf(Alice, 2), 0);
        assertEq(a.balanceOf(address(tVault), 2), 0);

        // A token deployed after the upgrade runs the new implementation from the start, and belongs
        // to whoever owns the vault by then.
        _transferTokenOwnership(address(tVault), Frank);
        BridgedERC1155 c = BridgedERC1155(_bridgeIn(eNftC, Carol, Carol, 1, 3));
        assertEq(IVersioned(address(c)).version(), 2);
        _assertIsBeaconProxyOf(address(c), address(tVault));
        assertEq(c.name(), "Collection C");
        assertEq(c.balanceOf(Carol, 1), 3);
        assertEq(c.owner(), Frank);
        assertEq(a.owner(), Emma);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Bridges in the token ids 1 and 2 of two collections and gives both bridged tokens
    /// state of every kind a bridged ERC1155 holds: balances per id, operator approvals, an owner
    /// that is not the vault owner (A), a pending owner and a pause (B).
    function _deployTwoTokensWithState() private returns (BridgedERC1155 a_, BridgedERC1155 b_) {
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100;
        amounts[1] = 50;
        a_ = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, tokenIds, amounts));
        amounts[0] = 10;
        amounts[1] = 20;
        b_ = BridgedERC1155(_bridgeIn(eNftB, Bob, Bob, tokenIds, amounts));

        vm.prank(Alice);
        a_.safeTransferFrom(Alice, Bob, 1, 30, "");
        vm.prank(Alice);
        a_.setApprovalForAll(Carol, true);
        _transferTokenOwnership(address(a_), Emma);

        vm.prank(Bob);
        b_.safeTransferFrom(Bob, Alice, 2, 5, "");
        vm.prank(Bob);
        b_.setApprovalForAll(Carol, true);
        vm.prank(deployer);
        b_.transferOwnership(Frank);
        vm.prank(deployer);
        b_.pause();
    }

    /// @dev Everything a `BridgedERC1155` holding the token ids 1 and 2 has that this test can
    /// observe.
    function _state(BridgedERC1155 _token) private view returns (bytes memory) {
        (address srcToken, uint256 srcChainId) = _token.canonical();
        return bytes.concat(
            abi.encode(_token.name(), _token.symbol(), _token.uri(1), srcToken, srcChainId),
            abi.encode(_token.owner(), _token.pendingOwner(), _token.paused()),
            abi.encode(
                _token.balanceOf(Alice, 1),
                _token.balanceOf(Alice, 2),
                _token.balanceOf(Bob, 1),
                _token.balanceOf(Bob, 2),
                _token.balanceOf(Carol, 1)
            ),
            abi.encode(_token.isApprovedForAll(Alice, Carol), _token.isApprovedForAll(Bob, Carol)),
            abi.encode(_initializedVersion(address(_token)))
        );
    }

    function test_init_RevertWhen_CalledOnVaultImplementation() public {
        address vaultImpl = tVault.impl();
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        ERC1155Vault(vaultImpl).init(Emma);
    }
}
