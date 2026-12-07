// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";

/// @dev Covers the ERC1155Vault as the beacon of the bridged tokens it deploys: which
/// implementation it accepts, how it deploys a token, that upgrading the vault switches the
/// implementation of all its beacon proxy tokens at once while every token keeps its own state and
/// owner, and that bridged tokens deployed earlier as ERC-1967 proxies are left alone.
/// @dev Tokens move through two real vaults and two real bridges, see `BridgedTokenBeaconTestBase`.
contract TestERC1155Vault_bridgedTokenBeacon is BridgedERC1155BeaconTestBase {
    /// @dev Everything a `BridgedERC1155` holding the token ids 1 and 2 has that this test can
    /// observe.
    struct TokenState {
        string name;
        string symbol;
        string uri;
        address srcToken;
        uint256 srcChainId;
        address owner;
        address pendingOwner;
        bool paused;
        uint256 aliceBalanceOf1;
        uint256 aliceBalanceOf2;
        uint256 bobBalanceOf1;
        uint256 bobBalanceOf2;
        uint256 carolBalanceOf1;
        bool carolIsOperatorOfAlice;
        bool carolIsOperatorOfBob;
        uint8 initializedVersion;
    }

    // ---------------------------------------------------------------
    // constructor / implementation
    // ---------------------------------------------------------------

    function test_constructor_RevertWhen_BridgedTokenImplHasNoCode() public {
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        new ERC1155Vault(address(resolver), address(0));

        // An EOA.
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        new ERC1155Vault(address(resolver), Carol);
    }

    function test_constructor_RevertWhen_BridgedTokenImplIsNotUUPSLogicContract() public {
        // Contracts that do not have `proxiableUUID()`: a plain collection and this test contract.
        vm.expectRevert();
        new ERC1155Vault(address(resolver), address(eNftA));

        vm.expectRevert();
        new ERC1155Vault(address(resolver), address(this));
    }

    function test_constructor_RevertWhen_BridgedTokenImplIsProxy() public {
        vm.chainId(taikoChainId);
        address impl = tVault.implementation();
        bytes memory delegated = "UUPSUpgradeable: must not be called through delegatecall";

        // A bridged token the vault deployed, i.e. a beacon proxy.
        address btoken = _bridgeIn(eNftA, Alice, Alice, 1, 10);
        vm.expectRevert(delegated);
        new ERC1155Vault(address(resolver), btoken);

        // A legacy bridged token, i.e. an ERC-1967 proxy over the implementation.
        address legacy = _deployLegacyBridgedToken(eNftB, impl);
        vm.expectRevert(delegated);
        new ERC1155Vault(address(resolver), legacy);

        // The vault proxy itself, which is a UUPS proxy too.
        vm.expectRevert(delegated);
        new ERC1155Vault(address(resolver), address(tVault));
    }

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
        BridgedERC1155 btoken = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, 1, 100));

        // Alice sends part of her tokens back: they are burned on Taiko.
        IBridge.Message memory sent = _sendToEthereum(address(btoken), Alice, Alice, 1, 40);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(btoken.balanceOf(Alice, 1), 60);
        assertEq(btoken.balanceOf(address(tVault), 1), 0);

        // The delivery fails for good on Ethereum, so the canonical tokens stay in the vault...
        _failDelivery(sent, eVault);
        assertEq(eNftA.balanceOf(address(eVault), 1), 100);
        assertEq(eNftA.balanceOf(Alice, 1), 0);

        // ...and the recall mints the burned tokens back to their sender on Taiko.
        vm.expectEmit();
        emit BaseNFTVault.TokenReleased(
            msgHash, Alice, address(eNftA), address(btoken), _toArray(1), _toArray(40)
        );
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(btoken.balanceOf(Alice, 1), 100);
    }

    // ---------------------------------------------------------------
    // upgradeTo: one vault upgrade switches every beacon proxy token
    // ---------------------------------------------------------------

    function test_upgradeTo_SwitchesImplementationOfAllBridgedTokensAtOnce() public {
        (BridgedERC1155 a, BridgedERC1155 b) = _deployTwoTokensWithState();
        TokenState memory stateA = _state(a);
        TokenState memory stateB = _state(b);

        // The snapshots hold what `_deployTwoTokensWithState` set up.
        assertEq(stateA.aliceBalanceOf1, 70);
        assertEq(stateA.aliceBalanceOf2, 50);
        assertEq(stateA.bobBalanceOf1, 30);
        assertTrue(stateA.carolIsOperatorOfAlice);
        assertFalse(stateA.carolIsOperatorOfBob);
        assertEq(stateA.owner, Emma);
        assertEq(stateB.bobBalanceOf1, 10);
        assertEq(stateB.bobBalanceOf2, 15);
        assertEq(stateB.aliceBalanceOf2, 5);
        assertTrue(stateB.carolIsOperatorOfBob);
        assertEq(stateB.pendingOwner, Frank);
        assertTrue(stateB.paused);

        address newTokenImpl = address(new BridgedERC1155_Versioned(address(tVault)));
        address newVaultImpl = address(new ERC1155Vault(address(resolver), newTokenImpl));
        vm.expectRevert();
        IVersioned(address(a)).version();
        vm.expectRevert();
        IVersioned(address(b)).version();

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
        _assertSameState(stateA, _state(a));
        _assertSameState(stateB, _state(b));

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

        // A token deployed after the upgrade runs the new implementation from the start.
        BridgedERC1155 c = BridgedERC1155(_bridgeIn(eNftC, Carol, Carol, 1, 3));
        assertEq(IVersioned(address(c)).version(), 2);
        _assertIsBeaconProxyOf(address(c), address(tVault));
        assertEq(c.name(), "Collection C");
        assertEq(c.balanceOf(Carol, 1), 3);
        assertEq(c.owner(), deployer);
    }

    function test_upgradeTo_RevertWhen_CallerIsNotVaultOwner() public {
        // The token has an owner of its own, who is not the owner of the vault.
        BridgedERC1155 btoken = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, 1, 10));
        _transferTokenOwnership(btoken, Emma);

        address tokenImpl = tVault.implementation();
        address vaultImpl = tVault.impl();
        address newTokenImpl = address(new BridgedERC1155_Versioned(address(tVault)));
        address newVaultImpl = address(new ERC1155Vault(address(resolver), newTokenImpl));

        // Route 1: upgrading the vault proxy. The token owner, a holder, the bridge, the token and
        // the vault itself are all turned away.
        address[5] memory callers =
            [Emma, Alice, address(tBridge), address(btoken), address(tVault)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            tVault.upgradeTo(newVaultImpl);

            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            tVault.upgradeToAndCall(newVaultImpl, "");
        }

        // Route 2: the UUPS functions of the token, which do not work on a beacon proxy, be it
        // for its owner, for the vault owner or for the vault.
        address[3] memory tokenCallers = [Emma, deployer, address(tVault)];
        for (uint256 i; i < tokenCallers.length; ++i) {
            vm.prank(tokenCallers[i]);
            vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
            btoken.upgradeTo(newTokenImpl);

            vm.prank(tokenCallers[i]);
            vm.expectRevert(bytes(NOT_ACTIVE_PROXY));
            btoken.upgradeToAndCall(newTokenImpl, "");
        }

        // Route 3: changing the beacon of the token, which only the owner of the token can. The
        // vault owner, the vault, the bridge and a holder cannot move somebody else's token.
        address[4] memory beaconCallers = [deployer, address(tVault), address(tBridge), Alice];
        for (uint256 i; i < beaconCallers.length; ++i) {
            vm.prank(beaconCallers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            btoken.upgradeBeaconTo(newVaultImpl);
        }

        // Route 4: the implementation contracts themselves, which nobody owns and nobody can
        // initialize.
        vm.prank(Emma);
        vm.expectRevert("Function must be called through delegatecall");
        BridgedERC1155(tokenImpl).upgradeTo(newTokenImpl);
        vm.prank(Emma);
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        BridgedERC1155(tokenImpl).init(Emma, address(eNftA), ethereumChainId, "X", "X");
        vm.prank(Emma);
        vm.expectRevert("Function must be called through delegatecall");
        ERC1155Vault(vaultImpl).upgradeTo(newVaultImpl);
        vm.prank(Emma);
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        ERC1155Vault(vaultImpl).init(Emma);

        // Nothing moved.
        assertEq(tVault.implementation(), tokenImpl);
        assertEq(tVault.impl(), vaultImpl);
        _assertIsBeaconProxyOf(address(btoken), address(tVault));
        vm.expectRevert();
        IVersioned(address(btoken)).version();

        // The vault owner is the only one who can change the implementation the vault provides,
        // also to a token it does not own. The owner of a token can only point that one token at
        // another beacon, see `BridgedTokenBeacon_upgradeBeaconTo.t.sol`.
        vm.prank(deployer);
        tVault.upgradeTo(newVaultImpl);
        assertEq(IVersioned(address(btoken)).version(), 2);
        assertEq(btoken.owner(), Emma);
    }

    /// @dev Whatever amounts of whichever token ids are minted to whichever holders and moved
    /// between them, a switch of implementation leaves every balance where it was, and the tokens
    /// keep moving afterwards.
    function testFuzz_upgradeTo_PreservesBalances(
        uint256[3] memory _holderSeeds,
        uint256[3] memory _tokenIds,
        uint256[3] memory _amounts,
        uint256 _transferAmount,
        uint8 _from,
        uint8 _to
    )
        public
    {
        address[3] memory holders;
        BridgedERC1155 btoken;
        for (uint256 i; i < 3; ++i) {
            holders[i] = vm.addr(bound(_holderSeeds[i], 1, type(uint128).max));
            _amounts[i] = bound(_amounts[i], 1, type(uint96).max);
            btoken = BridgedERC1155(
                _bridgeIn(eNftA, holders[i], holders[i], _tokenIds[i], _amounts[i])
            );
        }
        bytes memory minted = _balances(btoken, holders, _tokenIds);

        // Part of one holding changes hands before the switch.
        address from = holders[_from % 3];
        address to = holders[_to % 3];
        uint256 movedId = _tokenIds[_from % 3];
        _transferAmount = bound(_transferAmount, 0, btoken.balanceOf(from, movedId));
        vm.prank(from);
        btoken.safeTransferFrom(from, to, movedId, _transferAmount, "");
        bytes memory balances = _balances(btoken, holders, _tokenIds);

        _upgradeVault(address(new BridgedERC1155_Versioned(address(tVault))));

        assertEq(IVersioned(address(btoken)).version(), 2);
        assertEq(_balances(btoken, holders, _tokenIds), balances, "balances changed");

        // The move can be undone under the new implementation...
        vm.prank(to);
        btoken.safeTransferFrom(to, from, movedId, _transferAmount, "");
        assertEq(_balances(btoken, holders, _tokenIds), minted, "move not undone");

        // ...and a holding can be bridged back to Ethereum in full.
        uint256 balance = btoken.balanceOf(from, movedId);
        _deliver(_sendToEthereum(address(btoken), from, from, movedId, balance));
        assertEq(eNftA.balanceOf(from, movedId), balance);
        vm.chainId(taikoChainId);
        assertEq(btoken.balanceOf(from, movedId), 0);
    }

    /// @dev The balance of every holder in every token id, encoded for comparison.
    function _balances(
        BridgedERC1155 _token,
        address[3] memory _holders,
        uint256[3] memory _tokenIds
    )
        private
        view
        returns (bytes memory)
    {
        uint256[3][3] memory balances;
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                balances[i][j] = _token.balanceOf(_holders[i], _tokenIds[j]);
            }
        }
        return abi.encode(balances);
    }

    // ---------------------------------------------------------------
    // Ownership stays per token
    // ---------------------------------------------------------------

    function test_transferOwnership_OfVaultLeavesExistingTokenOwnersUnchanged() public {
        BridgedERC1155 a = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, 1, 10));
        BridgedERC1155 b = BridgedERC1155(_bridgeIn(eNftB, Bob, Bob, 1, 10));
        _transferTokenOwnership(b, Emma);

        // Step 1: nothing changes yet.
        vm.prank(deployer);
        tVault.transferOwnership(Frank);
        assertEq(tVault.owner(), deployer);
        assertEq(tVault.pendingOwner(), Frank);
        address newVaultImpl = address(
            new ERC1155Vault(
                address(resolver), address(new BridgedERC1155_Versioned(address(tVault)))
            )
        );
        vm.prank(Frank);
        vm.expectRevert(bytes(NOT_OWNER));
        tVault.upgradeTo(newVaultImpl);

        // Step 2.
        vm.prank(Frank);
        tVault.acceptOwnership();
        assertEq(tVault.owner(), Frank);

        // The existing tokens keep their owners...
        assertEq(a.owner(), deployer);
        assertEq(a.pendingOwner(), address(0));
        assertEq(b.owner(), Emma);
        assertEq(b.pendingOwner(), address(0));

        // ...who keep their powers, while the new vault owner has none over these tokens.
        vm.prank(Frank);
        vm.expectRevert(bytes(NOT_OWNER));
        a.pause();
        vm.prank(Frank);
        vm.expectRevert(bytes(NOT_OWNER));
        b.transferOwnership(Frank);

        // A pause by a token owner stops that token only.
        vm.prank(deployer);
        a.pause();
        assertTrue(a.paused());
        assertFalse(b.paused());
        assertFalse(tVault.paused());
        vm.prank(Alice);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        a.safeTransferFrom(Alice, Bob, 1, 1, "");
        vm.prank(Bob);
        b.safeTransferFrom(Bob, Alice, 1, 1, "");
        assertEq(b.balanceOf(Alice, 1), 1);
        vm.prank(deployer);
        a.unpause();

        // A token deployed after the change is owned by the new vault owner.
        BridgedERC1155 c = BridgedERC1155(_bridgeIn(eNftC, Carol, Carol, 1, 10));
        assertEq(c.owner(), Frank);

        // The implementation the vault provides to all three is in the hands of the new vault
        // owner alone.
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        tVault.upgradeTo(newVaultImpl);
        vm.prank(Frank);
        tVault.upgradeTo(newVaultImpl);
        assertEq(IVersioned(address(a)).version(), 2);
        assertEq(IVersioned(address(b)).version(), 2);
        assertEq(IVersioned(address(c)).version(), 2);
        assertEq(a.owner(), deployer);
        assertEq(b.owner(), Emma);
        assertEq(c.owner(), Frank);
    }

    // ---------------------------------------------------------------
    // Legacy bridged tokens: ERC-1967 proxies with their own implementation
    // ---------------------------------------------------------------

    function test_legacyToken_KeepsWorkingAndIsNotAffectedByVaultUpgrade() public {
        (BridgedERC1155 legacy, address legacyImpl) = _deployLegacyToken();
        uint256 vaultNonce = vm.getNonce(address(tVault));

        // Inbound: the vault mints the legacy token and deploys nothing.
        assertEq(_bridgeIn(eNftA, Alice, Alice, 1, 100), address(legacy));
        assertEq(vm.getNonce(address(tVault)), vaultNonce);
        assertEq(legacy.balanceOf(Alice, 1), 100);

        // A beacon proxy token for another collection lives in the same vault.
        BridgedERC1155 fresh = BridgedERC1155(_bridgeIn(eNftB, Bob, Bob, 1, 10));
        _assertIsBeaconProxyOf(address(fresh), address(tVault));
        assertEq(address(legacy).codehash, keccak256(type(ERC1967Proxy).runtimeCode));

        // The vault upgrade switches the beacon proxy token and leaves the legacy token alone.
        address newTokenImpl = address(new BridgedERC1155_Versioned(address(tVault)));
        vm.record();
        _upgradeVault(newTokenImpl);
        _assertNoStorageWrites(address(legacy));
        assertEq(tVault.implementation(), newTokenImpl);
        assertEq(IVersioned(address(fresh)).version(), 2);
        vm.expectRevert();
        IVersioned(address(legacy)).version();
        assertEq(legacy.impl(), legacyImpl);
        assertEq(_implementationSlot(address(legacy)), legacyImpl);
        assertEq(vm.load(address(legacy), BEACON_SLOT), bytes32(0));
        assertEq(legacy.balanceOf(Alice, 1), 100);
        assertEq(legacy.owner(), deployer);

        // It keeps working with the upgraded vault. Inbound...
        assertEq(_bridgeIn(eNftA, Alice, Alice, 2, 7), address(legacy));
        assertEq(legacy.balanceOf(Alice, 2), 7);

        // ...outbound: the vault burns it and the canonical tokens are released on Ethereum...
        _deliver(_sendToEthereum(address(legacy), Alice, Bob, 1, 40));
        assertEq(eNftA.balanceOf(Bob, 1), 40);
        vm.chainId(taikoChainId);
        assertEq(legacy.balanceOf(Alice, 1), 60);
        assertEq(legacy.balanceOf(address(tVault), 1), 0);

        // ...and a recalled message mints it back.
        IBridge.Message memory sent = _sendToEthereum(address(legacy), Alice, Alice, 1, 10);
        assertEq(legacy.balanceOf(Alice, 1), 50);
        _failDelivery(sent, eVault);
        tBridge.recallMessage(sent, "");
        assertEq(legacy.balanceOf(Alice, 1), 60);
    }

    function test_legacyToken_OwnerCanStillUpgradeItIndividually() public {
        (BridgedERC1155 legacy, address legacyImpl) = _deployLegacyToken();
        _bridgeIn(eNftA, Alice, Alice, 1, 100);
        BridgedERC1155 fresh = BridgedERC1155(_bridgeIn(eNftB, Bob, Bob, 1, 10));

        address originalTokenImpl = tVault.implementation();
        address newTokenImpl = address(new BridgedERC1155_Versioned(address(tVault)));
        _upgradeVault(newTokenImpl);

        // Not anybody.
        vm.prank(Alice);
        vm.expectRevert(bytes(NOT_OWNER));
        legacy.upgradeTo(newTokenImpl);
        vm.prank(address(tVault));
        vm.expectRevert(bytes(NOT_OWNER));
        legacy.upgradeTo(newTokenImpl);
        assertEq(legacy.impl(), legacyImpl);

        // Its owner brings it to the implementation the vault provides to its beacon proxies.
        assertEq(tVault.implementation(), newTokenImpl);
        vm.expectEmit();
        emit IERC1967.Upgraded(newTokenImpl);
        vm.prank(deployer);
        legacy.upgradeTo(newTokenImpl);

        assertEq(legacy.impl(), newTokenImpl);
        assertEq(_implementationSlot(address(legacy)), newTokenImpl);
        assertEq(IVersioned(address(legacy)).version(), 2);
        assertEq(legacy.balanceOf(Alice, 1), 100);
        assertEq(legacy.name(), "Collection A");

        // From then on it stays there: the next vault upgrade moves the beacon proxy token only.
        _upgradeVault(originalTokenImpl);
        vm.expectRevert();
        IVersioned(address(fresh)).version();
        assertEq(IVersioned(address(legacy)).version(), 2);
        assertEq(legacy.impl(), newTokenImpl);

        // And it is still minted and burned through the vault.
        _bridgeIn(eNftA, Alice, Alice, 1, 1);
        _sendToEthereum(address(legacy), Alice, Alice, 1, 51);
        assertEq(legacy.balanceOf(Alice, 1), 50);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Deploys a legacy bridged token for `eNftA`: an ERC-1967 proxy over an implementation
    /// of its own, the way the vault deployed bridged tokens before it became a beacon.
    function _deployLegacyToken() private returns (BridgedERC1155 legacy_, address legacyImpl_) {
        vm.chainId(taikoChainId);
        legacyImpl_ = address(new BridgedERC1155(address(tVault)));
        legacy_ = BridgedERC1155(_deployLegacyBridgedToken(eNftA, legacyImpl_));

        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eNftA)), address(legacy_));
        assertEq(legacy_.impl(), legacyImpl_);
        assertEq(_implementationSlot(address(legacy_)), legacyImpl_);
        assertEq(vm.load(address(legacy_), BEACON_SLOT), bytes32(0));
        assertEq(legacy_.owner(), deployer);
        assertTrue(legacyImpl_ != tVault.implementation());
    }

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
        _transferTokenOwnership(a_, Emma);

        vm.prank(Bob);
        b_.safeTransferFrom(Bob, Alice, 2, 5, "");
        vm.prank(Bob);
        b_.setApprovalForAll(Carol, true);
        vm.prank(deployer);
        b_.transferOwnership(Frank);
        vm.prank(deployer);
        b_.pause();
    }

    /// @dev Hands `_token` over to `_newOwner` in the two steps `Ownable2Step` takes.
    function _transferTokenOwnership(BridgedERC1155 _token, address _newOwner) private {
        address tokenOwner = _token.owner();
        vm.prank(tokenOwner);
        _token.transferOwnership(_newOwner);
        vm.prank(_newOwner);
        _token.acceptOwnership();
        assertEq(_token.owner(), _newOwner);
    }

    function _state(BridgedERC1155 _token) private view returns (TokenState memory state_) {
        state_.name = _token.name();
        state_.symbol = _token.symbol();
        state_.uri = _token.uri(1);
        (state_.srcToken, state_.srcChainId) = _token.canonical();
        state_.owner = _token.owner();
        state_.pendingOwner = _token.pendingOwner();
        state_.paused = _token.paused();
        state_.aliceBalanceOf1 = _token.balanceOf(Alice, 1);
        state_.aliceBalanceOf2 = _token.balanceOf(Alice, 2);
        state_.bobBalanceOf1 = _token.balanceOf(Bob, 1);
        state_.bobBalanceOf2 = _token.balanceOf(Bob, 2);
        state_.carolBalanceOf1 = _token.balanceOf(Carol, 1);
        state_.carolIsOperatorOfAlice = _token.isApprovedForAll(Alice, Carol);
        state_.carolIsOperatorOfBob = _token.isApprovedForAll(Bob, Carol);
        state_.initializedVersion = _initializedVersion(address(_token));
    }

    function _assertSameState(
        TokenState memory _before,
        TokenState memory _after
    )
        private
        pure
    {
        assertEq(_after.name, _before.name, "name");
        assertEq(_after.symbol, _before.symbol, "symbol");
        assertEq(_after.uri, _before.uri, "uri");
        assertEq(_after.srcToken, _before.srcToken, "canonical token");
        assertEq(_after.srcChainId, _before.srcChainId, "canonical chain");
        assertEq(_after.owner, _before.owner, "owner");
        assertEq(_after.pendingOwner, _before.pendingOwner, "pending owner");
        assertEq(_after.paused, _before.paused, "paused");
        assertEq(_after.aliceBalanceOf1, _before.aliceBalanceOf1, "Alice's balance of 1");
        assertEq(_after.aliceBalanceOf2, _before.aliceBalanceOf2, "Alice's balance of 2");
        assertEq(_after.bobBalanceOf1, _before.bobBalanceOf1, "Bob's balance of 1");
        assertEq(_after.bobBalanceOf2, _before.bobBalanceOf2, "Bob's balance of 2");
        assertEq(_after.carolBalanceOf1, _before.carolBalanceOf1, "Carol's balance of 1");
        assertEq(_after.carolIsOperatorOfAlice, _before.carolIsOperatorOfAlice, "operator of Alice");
        assertEq(_after.carolIsOperatorOfBob, _before.carolIsOperatorOfBob, "operator of Bob");
        assertEq(_after.initializedVersion, _before.initializedVersion, "initialized version");
    }
}
