// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";

/// @dev Covers the ERC721Vault as the beacon of the bridged tokens it deploys: which
/// implementation it accepts, how it deploys a token, that upgrading the vault switches the
/// implementation of all its beacon proxy tokens at once while every token keeps its own state and
/// owner, and that bridged tokens deployed earlier as ERC-1967 proxies are left alone.
/// @dev Tokens move through two real vaults and two real bridges, see `BridgedTokenBeaconTestBase`.
contract TestERC721Vault_bridgedTokenBeacon is BridgedERC721BeaconTestBase {
    /// @dev Everything a `BridgedERC721` holding the token ids 1, 2 and 3 has that this test can
    /// observe.
    struct TokenState {
        string name;
        string symbol;
        address srcToken;
        uint256 srcChainId;
        address owner;
        address pendingOwner;
        bool paused;
        address ownerOf1;
        address ownerOf2;
        address ownerOf3;
        uint256 aliceBalance;
        uint256 bobBalance;
        address approvedFor1;
        address approvedFor2;
        bool carolIsOperatorOfAlice;
        bool carolIsOperatorOfBob;
        string tokenURI1;
        uint8 initializedVersion;
    }

    // ---------------------------------------------------------------
    // constructor / implementation
    // ---------------------------------------------------------------

    function test_constructor_RevertWhen_BridgedTokenImplHasNoCode() public {
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        new ERC721Vault(address(resolver), address(0));

        // An EOA.
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        new ERC721Vault(address(resolver), Carol);
    }

    function test_constructor_RevertWhen_BridgedTokenImplIsNotUUPSLogicContract() public {
        // Contracts that do not have `proxiableUUID()`: a plain collection and this test contract.
        vm.expectRevert();
        new ERC721Vault(address(resolver), address(eNftA));

        vm.expectRevert();
        new ERC721Vault(address(resolver), address(this));
    }

    function test_constructor_RevertWhen_BridgedTokenImplIsProxy() public {
        vm.chainId(taikoChainId);
        address impl = tVault.implementation();
        bytes memory delegated = "UUPSUpgradeable: must not be called through delegatecall";

        // A bridged token the vault deployed, i.e. a beacon proxy.
        address btoken = _bridgeIn(eNftA, Alice, Alice, 1);
        vm.expectRevert(delegated);
        new ERC721Vault(address(resolver), btoken);

        // A legacy bridged token, i.e. an ERC-1967 proxy over the implementation.
        address legacy = _deployLegacyBridgedToken(eNftB, impl);
        vm.expectRevert(delegated);
        new ERC721Vault(address(resolver), legacy);

        // The vault proxy itself, which is a UUPS proxy too.
        vm.expectRevert(delegated);
        new ERC721Vault(address(resolver), address(tVault));
    }

    function test_implementation_ReturnsConstructorArgument() public {
        vm.chainId(taikoChainId);

        // On an implementation...
        address tokenImpl = address(new BridgedERC721(address(tVault)));
        ERC721Vault vaultImpl = new ERC721Vault(address(resolver), tokenImpl);
        assertEq(vaultImpl.implementation(), tokenImpl);

        // ...and through the proxy, where it is the bridged token implementation the vault was
        // deployed with, bound to the vault proxy. It is not the implementation of the vault.
        address current = tVault.implementation();
        assertEq(ERC721Vault(tVault.impl()).implementation(), current);
        assertEq(BridgedERC721(current).erc721Vault(), address(tVault));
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
        IBridge.Message memory message = _sendToTaiko(eNftB, Alice, Bob, tokenIds);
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
            ethereumChainId, address(eNftB), expectedToken, "NFTB", "Collection B"
        );
        vm.expectEmit();
        emit BaseNFTVault.TokenReceived(
            msgHash,
            Alice,
            Bob,
            ethereumChainId,
            address(eNftB),
            expectedToken,
            tokenIds,
            new uint256[](2)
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
        assertEq(ctokenSymbol, "NFTB");
        assertEq(ctokenName, "Collection B");
        assertEq(vm.getNonce(address(tVault)), vaultNonce + 1);

        // The token is a beacon proxy that follows the vault and it is initialized.
        _assertIsBeaconProxyOf(expectedToken, address(tVault));
        BridgedERC721 btoken = BridgedERC721(expectedToken);
        assertEq(btoken.name(), "Collection B");
        assertEq(btoken.symbol(), "NFTB");
        (address canonicalToken, uint256 canonicalChainId) = btoken.canonical();
        assertEq(canonicalToken, address(eNftB));
        assertEq(canonicalChainId, ethereumChainId);
        assertEq(btoken.erc721Vault(), address(tVault));
        assertEq(btoken.ownerOf(7), Bob);
        assertEq(btoken.ownerOf(8), Bob);
        assertEq(btoken.balanceOf(Bob), 2);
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
        assertEq(_bridgeIn(eNftB, Alice, Carol, 9), expectedToken);
        assertEq(vm.getNonce(address(tVault)), vaultNonce + 1);
        assertEq(btoken.ownerOf(9), Carol);
    }

    function test_onMessageRecalled_RemintsBurnedBeaconProxyToken() public {
        BridgedERC721 btoken = BridgedERC721(_bridgeIn(eNftA, Alice, Alice, 1));

        // Alice sends the token back: it is burned on Taiko.
        IBridge.Message memory sent = _sendToEthereum(address(btoken), Alice, Alice, 1);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(btoken.balanceOf(Alice), 0);
        vm.expectRevert("ERC721: invalid token ID");
        btoken.ownerOf(1);

        // The delivery fails for good on Ethereum, so the canonical token stays in the vault...
        _failDelivery(sent, eVault);
        assertEq(eNftA.ownerOf(1), address(eVault));

        // ...and the recall mints the burned token back to its sender on Taiko.
        vm.expectEmit();
        emit BaseNFTVault.TokenReleased(
            msgHash, Alice, address(eNftA), address(btoken), _toArray(1), new uint256[](1)
        );
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(btoken.ownerOf(1), Alice);
        assertEq(btoken.balanceOf(Alice), 1);
    }

    // ---------------------------------------------------------------
    // upgradeTo: one vault upgrade switches every beacon proxy token
    // ---------------------------------------------------------------

    function test_upgradeTo_SwitchesImplementationOfAllBridgedTokensAtOnce() public {
        (BridgedERC721 a, BridgedERC721 b) = _deployTwoTokensWithState();
        TokenState memory stateA = _state(a);
        TokenState memory stateB = _state(b);

        // The snapshots hold what `_deployTwoTokensWithState` set up.
        assertEq(stateA.ownerOf1, Alice);
        assertEq(stateA.ownerOf3, Bob);
        assertEq(stateA.aliceBalance, 2);
        assertEq(stateA.approvedFor1, Carol);
        assertTrue(stateA.carolIsOperatorOfBob);
        assertEq(stateA.owner, Emma);
        assertEq(stateB.ownerOf1, Bob);
        assertEq(stateB.bobBalance, 3);
        assertEq(stateB.approvedFor2, Alice);
        assertEq(stateB.pendingOwner, Frank);
        assertTrue(stateB.paused);

        address newTokenImpl = address(new BridgedERC721_Versioned(address(tVault)));
        address newVaultImpl = address(new ERC721Vault(address(resolver), newTokenImpl));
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

        // And it is still live state under the new implementation. Approvals:
        vm.prank(Carol);
        a.transferFrom(Alice, Carol, 1);
        assertEq(a.ownerOf(1), Carol);
        vm.prank(Carol);
        a.transferFrom(Bob, Carol, 3);
        assertEq(a.ownerOf(3), Carol);

        // B is still paused, until its owner unpauses it, and its pending owner can still accept.
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        b.transferFrom(Bob, Alice, 1);
        vm.prank(deployer);
        b.unpause();
        vm.prank(Alice);
        b.transferFrom(Bob, Alice, 2);
        assertEq(b.ownerOf(2), Alice);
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
        assertEq(_bridgeIn(eNftA, Alice, Alice, 4), address(a));
        assertEq(a.ownerOf(4), Alice);
        _deliver(_sendToEthereum(address(a), Alice, David, 2));
        assertEq(eNftA.ownerOf(2), David);
        vm.chainId(taikoChainId);
        vm.expectRevert("ERC721: invalid token ID");
        a.ownerOf(2);

        // A token deployed after the upgrade runs the new implementation from the start.
        BridgedERC721 c = BridgedERC721(_bridgeIn(eNftC, Carol, Carol, 1));
        assertEq(IVersioned(address(c)).version(), 2);
        _assertIsBeaconProxyOf(address(c), address(tVault));
        assertEq(c.name(), "Collection C");
        assertEq(c.ownerOf(1), Carol);
        assertEq(c.owner(), deployer);
    }

    function test_upgradeTo_RevertWhen_CallerIsNotVaultOwner() public {
        // The token has an owner of its own, who is not the owner of the vault.
        BridgedERC721 btoken = BridgedERC721(_bridgeIn(eNftA, Alice, Alice, 1));
        _transferTokenOwnership(btoken, Emma);

        address tokenImpl = tVault.implementation();
        address vaultImpl = tVault.impl();
        address newTokenImpl = address(new BridgedERC721_Versioned(address(tVault)));
        address newVaultImpl = address(new ERC721Vault(address(resolver), newTokenImpl));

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
        BridgedERC721(tokenImpl).upgradeTo(newTokenImpl);
        vm.prank(Emma);
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        BridgedERC721(tokenImpl).init(Emma, address(eNftA), ethereumChainId, "X", "X");
        vm.prank(Emma);
        vm.expectRevert("Function must be called through delegatecall");
        ERC721Vault(vaultImpl).upgradeTo(newVaultImpl);
        vm.prank(Emma);
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        ERC721Vault(vaultImpl).init(Emma);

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

    /// @dev Whichever token ids are minted to whichever holders and moved between them, a switch
    /// of implementation leaves every token with its holder, and the tokens keep moving afterwards.
    function testFuzz_upgradeTo_PreservesTokenHolders(
        uint256[3] memory _holderSeeds,
        uint256[3] memory _tokenIds,
        uint8 _moved,
        uint8 _to
    )
        public
    {
        vm.assume(_tokenIds[0] != _tokenIds[1]);
        vm.assume(_tokenIds[0] != _tokenIds[2]);
        vm.assume(_tokenIds[1] != _tokenIds[2]);

        address[3] memory holders;
        BridgedERC721 btoken;
        for (uint256 i; i < 3; ++i) {
            holders[i] = vm.addr(bound(_holderSeeds[i], 1, type(uint128).max));
            btoken = BridgedERC721(_bridgeIn(eNftA, holders[i], holders[i], _tokenIds[i]));
        }

        // One of the tokens changes hands before the switch.
        uint256 movedId = _tokenIds[_moved % 3];
        address from = holders[_moved % 3];
        address to = holders[_to % 3];
        vm.prank(from);
        btoken.transferFrom(from, to, movedId);

        address[3] memory tokenHolders;
        uint256[3] memory balances;
        for (uint256 i; i < 3; ++i) {
            tokenHolders[i] = btoken.ownerOf(_tokenIds[i]);
            balances[i] = btoken.balanceOf(holders[i]);
        }
        assertEq(tokenHolders[_moved % 3], to);

        _upgradeVault(address(new BridgedERC721_Versioned(address(tVault))));

        assertEq(IVersioned(address(btoken)).version(), 2);
        for (uint256 i; i < 3; ++i) {
            assertEq(btoken.ownerOf(_tokenIds[i]), tokenHolders[i]);
            assertEq(btoken.balanceOf(holders[i]), balances[i]);
        }

        // The move can be undone under the new implementation...
        vm.prank(to);
        btoken.transferFrom(to, from, movedId);
        assertEq(btoken.ownerOf(movedId), from);

        // ...and the token can be bridged back to Ethereum.
        _deliver(_sendToEthereum(address(btoken), from, from, movedId));
        assertEq(eNftA.ownerOf(movedId), from);
    }

    // ---------------------------------------------------------------
    // Ownership stays per token
    // ---------------------------------------------------------------

    function test_transferOwnership_OfVaultLeavesExistingTokenOwnersUnchanged() public {
        BridgedERC721 a = BridgedERC721(_bridgeIn(eNftA, Alice, Alice, 1));
        BridgedERC721 b = BridgedERC721(_bridgeIn(eNftB, Bob, Bob, 1));
        _transferTokenOwnership(b, Emma);

        // Step 1: nothing changes yet.
        vm.prank(deployer);
        tVault.transferOwnership(Frank);
        assertEq(tVault.owner(), deployer);
        assertEq(tVault.pendingOwner(), Frank);
        address newVaultImpl = address(
            new ERC721Vault(
                address(resolver), address(new BridgedERC721_Versioned(address(tVault)))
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
        a.transferFrom(Alice, Bob, 1);
        vm.prank(Bob);
        b.transferFrom(Bob, Alice, 1);
        assertEq(b.ownerOf(1), Alice);
        vm.prank(deployer);
        a.unpause();

        // A token deployed after the change is owned by the new vault owner.
        BridgedERC721 c = BridgedERC721(_bridgeIn(eNftC, Carol, Carol, 1));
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
        (BridgedERC721 legacy, address legacyImpl) = _deployLegacyToken();
        uint256 vaultNonce = vm.getNonce(address(tVault));

        // Inbound: the vault mints the legacy token and deploys nothing.
        assertEq(_bridgeIn(eNftA, Alice, Alice, 1), address(legacy));
        assertEq(vm.getNonce(address(tVault)), vaultNonce);
        assertEq(legacy.ownerOf(1), Alice);

        // A beacon proxy token for another collection lives in the same vault.
        BridgedERC721 fresh = BridgedERC721(_bridgeIn(eNftB, Bob, Bob, 1));
        _assertIsBeaconProxyOf(address(fresh), address(tVault));
        assertEq(address(legacy).codehash, keccak256(type(ERC1967Proxy).runtimeCode));

        // The vault upgrade switches the beacon proxy token and leaves the legacy token alone.
        address newTokenImpl = address(new BridgedERC721_Versioned(address(tVault)));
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
        assertEq(legacy.ownerOf(1), Alice);
        assertEq(legacy.owner(), deployer);

        // It keeps working with the upgraded vault. Inbound...
        assertEq(_bridgeIn(eNftA, Alice, Alice, 2), address(legacy));
        assertEq(legacy.balanceOf(Alice), 2);

        // ...outbound: the vault burns it and the canonical token is released on Ethereum...
        _deliver(_sendToEthereum(address(legacy), Alice, Bob, 1));
        assertEq(eNftA.ownerOf(1), Bob);
        vm.chainId(taikoChainId);
        vm.expectRevert("ERC721: invalid token ID");
        legacy.ownerOf(1);

        // ...and a recalled message mints it back.
        IBridge.Message memory sent = _sendToEthereum(address(legacy), Alice, Alice, 2);
        _failDelivery(sent, eVault);
        tBridge.recallMessage(sent, "");
        assertEq(legacy.ownerOf(2), Alice);
    }

    function test_legacyToken_OwnerCanStillUpgradeItIndividually() public {
        (BridgedERC721 legacy, address legacyImpl) = _deployLegacyToken();
        _bridgeIn(eNftA, Alice, Alice, 1);
        BridgedERC721 fresh = BridgedERC721(_bridgeIn(eNftB, Bob, Bob, 1));

        address originalTokenImpl = tVault.implementation();
        address newTokenImpl = address(new BridgedERC721_Versioned(address(tVault)));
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
        assertEq(legacy.ownerOf(1), Alice);
        assertEq(legacy.name(), "Collection A");

        // From then on it stays there: the next vault upgrade moves the beacon proxy token only.
        _upgradeVault(originalTokenImpl);
        vm.expectRevert();
        IVersioned(address(fresh)).version();
        assertEq(IVersioned(address(legacy)).version(), 2);
        assertEq(legacy.impl(), newTokenImpl);

        // And it is still minted and burned through the vault.
        _bridgeIn(eNftA, Alice, Alice, 2);
        _sendToEthereum(address(legacy), Alice, Alice, 1);
        assertEq(legacy.balanceOf(Alice), 1);
        assertEq(legacy.ownerOf(2), Alice);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Deploys a legacy bridged token for `eNftA`: an ERC-1967 proxy over an implementation
    /// of its own, the way the vault deployed bridged tokens before it became a beacon.
    function _deployLegacyToken() private returns (BridgedERC721 legacy_, address legacyImpl_) {
        vm.chainId(taikoChainId);
        legacyImpl_ = address(new BridgedERC721(address(tVault)));
        legacy_ = BridgedERC721(_deployLegacyBridgedToken(eNftA, legacyImpl_));

        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eNftA)), address(legacy_));
        assertEq(legacy_.impl(), legacyImpl_);
        assertEq(_implementationSlot(address(legacy_)), legacyImpl_);
        assertEq(vm.load(address(legacy_), BEACON_SLOT), bytes32(0));
        assertEq(legacy_.owner(), deployer);
        assertTrue(legacyImpl_ != tVault.implementation());
    }

    /// @dev Bridges in the token ids 1, 2 and 3 of two collections and gives both bridged tokens
    /// state of every kind a bridged ERC721 holds: holders, single token approvals, operator
    /// approvals, an owner that is not the vault owner (A), a pending owner and a pause (B).
    function _deployTwoTokensWithState() private returns (BridgedERC721 a_, BridgedERC721 b_) {
        uint256[] memory tokenIds = new uint256[](3);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        tokenIds[2] = 3;
        a_ = BridgedERC721(_bridgeIn(eNftA, Alice, Alice, tokenIds));
        b_ = BridgedERC721(_bridgeIn(eNftB, Bob, Bob, tokenIds));

        vm.prank(Alice);
        a_.transferFrom(Alice, Bob, 3);
        vm.prank(Alice);
        a_.approve(Carol, 1);
        vm.prank(Bob);
        a_.setApprovalForAll(Carol, true);
        _transferTokenOwnership(a_, Emma);

        vm.prank(Bob);
        b_.approve(Alice, 2);
        vm.prank(Alice);
        b_.setApprovalForAll(Carol, true);
        vm.prank(deployer);
        b_.transferOwnership(Frank);
        vm.prank(deployer);
        b_.pause();
    }

    /// @dev Hands `_token` over to `_newOwner` in the two steps `Ownable2Step` takes.
    function _transferTokenOwnership(BridgedERC721 _token, address _newOwner) private {
        address tokenOwner = _token.owner();
        vm.prank(tokenOwner);
        _token.transferOwnership(_newOwner);
        vm.prank(_newOwner);
        _token.acceptOwnership();
        assertEq(_token.owner(), _newOwner);
    }

    function _state(BridgedERC721 _token) private view returns (TokenState memory state_) {
        state_.name = _token.name();
        state_.symbol = _token.symbol();
        (state_.srcToken, state_.srcChainId) = _token.canonical();
        state_.owner = _token.owner();
        state_.pendingOwner = _token.pendingOwner();
        state_.paused = _token.paused();
        state_.ownerOf1 = _token.ownerOf(1);
        state_.ownerOf2 = _token.ownerOf(2);
        state_.ownerOf3 = _token.ownerOf(3);
        state_.aliceBalance = _token.balanceOf(Alice);
        state_.bobBalance = _token.balanceOf(Bob);
        state_.approvedFor1 = _token.getApproved(1);
        state_.approvedFor2 = _token.getApproved(2);
        state_.carolIsOperatorOfAlice = _token.isApprovedForAll(Alice, Carol);
        state_.carolIsOperatorOfBob = _token.isApprovedForAll(Bob, Carol);
        state_.tokenURI1 = _token.tokenURI(1);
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
        assertEq(_after.srcToken, _before.srcToken, "canonical token");
        assertEq(_after.srcChainId, _before.srcChainId, "canonical chain");
        assertEq(_after.owner, _before.owner, "owner");
        assertEq(_after.pendingOwner, _before.pendingOwner, "pending owner");
        assertEq(_after.paused, _before.paused, "paused");
        assertEq(_after.ownerOf1, _before.ownerOf1, "holder of 1");
        assertEq(_after.ownerOf2, _before.ownerOf2, "holder of 2");
        assertEq(_after.ownerOf3, _before.ownerOf3, "holder of 3");
        assertEq(_after.aliceBalance, _before.aliceBalance, "balance of Alice");
        assertEq(_after.bobBalance, _before.bobBalance, "balance of Bob");
        assertEq(_after.approvedFor1, _before.approvedFor1, "approved for 1");
        assertEq(_after.approvedFor2, _before.approvedFor2, "approved for 2");
        assertEq(_after.carolIsOperatorOfAlice, _before.carolIsOperatorOfAlice, "operator of Alice");
        assertEq(_after.carolIsOperatorOfBob, _before.carolIsOperatorOfBob, "operator of Bob");
        assertEq(_after.tokenURI1, _before.tokenURI1, "token URI");
        assertEq(_after.initializedVersion, _before.initializedVersion, "initialized version");
    }
}
