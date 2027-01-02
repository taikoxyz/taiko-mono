// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";

/// @dev Covers the ERC20Vault as the beacon of the bridged tokens it deploys: which implementation
/// it accepts, how it deploys a token, that upgrading the vault switches the implementation of all
/// its beacon proxy tokens at once while every token keeps its own state and owner, and that
/// bridged tokens deployed earlier as ERC-1967 proxies are left alone.
/// @dev Tokens move through two real vaults and two real bridges, see `BridgedTokenBeaconTestBase`.
contract TestERC20Vault_bridgedTokenBeacon is BridgedERC20BeaconTestBase {
    // ---------------------------------------------------------------
    // constructor / implementation
    // ---------------------------------------------------------------

    function test_constructor_RevertWhen_BridgedTokenImplHasNoCode() public {
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        new ERC20Vault(address(resolver), address(0), address(0));

        // An EOA.
        vm.expectRevert(BaseVault.VAULT_INVALID_BTOKEN_IMPL.selector);
        new ERC20Vault(address(resolver), address(0), Carol);
    }

    function test_constructor_RevertWhen_BridgedTokenImplIsNotUUPSLogicContract() public {
        // A plain token, which does not have `proxiableUUID()`.
        vm.expectRevert();
        new ERC20Vault(address(resolver), address(0), address(eTokenA));
    }

    function test_constructor_RevertWhen_BridgedTokenImplIsProxy() public {
        vm.chainId(taikoChainId);
        address impl = tVault.implementation();
        bytes memory delegated = "UUPSUpgradeable: must not be called through delegatecall";

        // A bridged token the vault deployed, i.e. a beacon proxy.
        address btoken = _bridgeIn(eTokenA, Alice, Alice, 1 ether);
        vm.expectRevert(delegated);
        new ERC20Vault(address(resolver), address(0), btoken);

        // A legacy bridged token, i.e. an ERC-1967 proxy over the implementation.
        address legacy = _deployLegacyBridgedToken(eTokenB, impl);
        vm.expectRevert(delegated);
        new ERC20Vault(address(resolver), address(0), legacy);

        // The vault proxy itself, which is a UUPS proxy too.
        vm.expectRevert(delegated);
        new ERC20Vault(address(resolver), address(0), address(tVault));
    }

    function test_implementation_ReturnsConstructorArgument() public {
        vm.chainId(taikoChainId);

        // On an implementation...
        address tokenImpl = address(new BridgedERC20V2(address(tVault)));
        ERC20Vault vaultImpl = new ERC20Vault(address(resolver), address(0), tokenImpl);
        assertEq(vaultImpl.implementation(), tokenImpl);

        // ...and through the proxy, where it is the bridged token implementation the vault was
        // deployed with, bound to the vault proxy. It is not the implementation of the vault.
        address current = tVault.implementation();
        assertEq(ERC20Vault(tVault.impl()).implementation(), current);
        assertEq(BridgedERC20V2(current).erc20Vault(), address(tVault));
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
        IBridge.Message memory message = _sendToTaiko(eTokenB, Alice, Bob, 2_500_000);
        bytes32 msgHash = eBridge.hashMessage(message);

        vm.chainId(taikoChainId);
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eTokenB)), address(0));
        // The vault deploys the token with CREATE, so its address is known in advance.
        address expectedToken = _nextCreateAddress(address(tVault));
        uint256 vaultNonce = vm.getNonce(address(tVault));

        vm.expectEmit();
        emit IERC1967.BeaconUpgraded(address(tVault));
        vm.expectEmit();
        emit ERC20Vault.BridgedTokenDeployed(
            ethereumChainId, address(eTokenB), expectedToken, "TKB", "Token B", 6
        );
        vm.expectEmit();
        emit ERC20Vault.TokenReceived(
            msgHash, Alice, Bob, ethereumChainId, address(eTokenB), expectedToken, 2_500_000
        );
        vm.prank(Bob);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.DONE);

        // The vault knows the token in both directions.
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eTokenB)), expectedToken);
        (
            uint64 ctokenChainId,
            address ctokenAddr,
            uint8 ctokenDecimals,
            string memory ctokenSymbol,
            string memory ctokenName
        ) = tVault.bridgedToCanonical(expectedToken);
        assertEq(ctokenChainId, ethereumChainId);
        assertEq(ctokenAddr, address(eTokenB));
        assertEq(ctokenDecimals, 6);
        assertEq(ctokenSymbol, "TKB");
        assertEq(ctokenName, "Token B");
        assertEq(vm.getNonce(address(tVault)), vaultNonce + 1);

        // The token is a beacon proxy that follows the vault and it is initialized.
        _assertIsBeaconProxyOf(expectedToken, address(tVault));
        BridgedERC20V2 btoken = BridgedERC20V2(expectedToken);
        assertEq(btoken.name(), "Token B");
        assertEq(btoken.symbol(), "TKB");
        assertEq(btoken.decimals(), 6);
        (address canonicalToken, uint256 canonicalChainId) = btoken.canonical();
        assertEq(canonicalToken, address(eTokenB));
        assertEq(canonicalChainId, ethereumChainId);
        assertEq(btoken.erc20Vault(), address(tVault));
        assertEq(btoken.balanceOf(Bob), 2_500_000);
        assertEq(btoken.totalSupply(), 2_500_000);
        assertFalse(btoken.paused());
        assertEq(_initializedVersion(expectedToken), 2);
        assertEq(btoken.DOMAIN_SEPARATOR(), _domainSeparator(expectedToken, "Token B", "1"));

        // Its owner is the owner the vault has at that moment.
        assertEq(btoken.owner(), tVault.owner());
        assertEq(btoken.owner(), deployer);
        assertEq(btoken.pendingOwner(), address(0));
    }

    // ---------------------------------------------------------------
    // Round trip and recall through a beacon proxy token
    // ---------------------------------------------------------------

    function test_sendToken_RoundTripThroughBeaconProxyToken() public {
        // Receive: the canonical tokens are locked on Ethereum and minted on Taiko.
        BridgedERC20V2 btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        assertEq(eTokenA.balanceOf(address(eVault)), 100 ether);
        assertEq(eTokenA.balanceOf(Alice), 0);
        assertEq(btoken.balanceOf(Alice), 100 ether);

        // Transfer, directly and through an allowance.
        vm.prank(Alice);
        assertTrue(btoken.transfer(Bob, 30 ether));
        vm.prank(Alice);
        btoken.approve(Carol, 5 ether);
        vm.prank(Carol);
        assertTrue(btoken.transferFrom(Alice, Carol, 5 ether));
        assertEq(btoken.balanceOf(Alice), 65 ether);
        assertEq(btoken.balanceOf(Bob), 30 ether);
        assertEq(btoken.balanceOf(Carol), 5 ether);

        // Send back: Bob's tokens are burned on Taiko...
        vm.prank(Bob);
        btoken.approve(address(tVault), 20 ether);
        ERC20Vault.BridgeTransferOp memory op =
            _op(ethereumChainId, David, address(btoken), 20 ether);
        vm.expectEmit();
        emit IERC20.Transfer(address(tVault), address(0), 20 ether);
        vm.prank(Bob);
        IBridge.Message memory back = tVault.sendToken(op);

        assertEq(btoken.balanceOf(Bob), 10 ether);
        assertEq(btoken.balanceOf(address(tVault)), 0);
        assertEq(btoken.totalSupply(), 80 ether);

        // ...and the canonical tokens are released on Ethereum.
        _deliver(back);
        assertEq(eTokenA.balanceOf(David), 20 ether);
        assertEq(eTokenA.balanceOf(address(eVault)), 80 ether);
    }

    function test_onMessageRecalled_RemintsBurnedBeaconProxyTokens() public {
        uint256 amount = type(uint96).max;
        BridgedERC20V2 btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, amount));

        IBridge.Message memory sent = _sendToEthereum(address(btoken), Alice, Alice, 40 ether);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(btoken.balanceOf(Alice), amount - 40 ether);
        assertEq(btoken.totalSupply(), amount - 40 ether);

        // The delivery fails for good on Ethereum, so nothing is released there...
        _failDelivery(sent, eVault);
        assertEq(eTokenA.balanceOf(Alice), 0);

        // ...and the recall mints the burned tokens back to their sender on Taiko.
        vm.expectEmit();
        emit ERC20Vault.TokenReleased(msgHash, Alice, address(eTokenA), address(btoken), 40 ether);
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(btoken.balanceOf(Alice), amount);
        assertEq(btoken.totalSupply(), amount);
        assertEq(eTokenA.balanceOf(address(eVault)), amount);

        _deliver(_sendToEthereum(address(btoken), Alice, Alice, amount));
        assertEq(btoken.totalSupply(), 0);
        assertEq(eTokenA.balanceOf(Alice), amount);
    }

    // ---------------------------------------------------------------
    // upgradeTo: one vault upgrade switches every beacon proxy token
    // ---------------------------------------------------------------

    function test_upgradeTo_SwitchesImplementationOfAllBridgedTokensAtOnce() public {
        (BridgedERC20V2 a, BridgedERC20V2 b, BridgedERC20V2 c) = _deployThreeTokensWithState();
        bytes memory stateA = _state(a);
        bytes memory stateB = _state(b);
        bytes memory stateC = _state(c);

        // The snapshots cover what `_deployThreeTokensWithState` set up.
        assertEq(a.balanceOf(Alice), 75 ether);
        assertEq(a.balanceOf(Bob), 25 ether);
        assertEq(a.allowance(Alice, Bob), 10 ether);
        assertEq(a.allowance(Alice, Carol), 3 ether);
        assertEq(a.nonces(Alice), 1);
        assertEq(a.pendingOwner(), Frank);
        assertTrue(b.paused());
        assertEq(b.decimals(), 6);
        assertEq(c.owner(), Emma);
        assertEq(c.balanceOf(Carol), 6e8);

        address newTokenImpl = address(new BridgedERC20V2_VersionedAs(address(tVault), 3));
        address newVaultImpl = address(new ERC20Vault(address(resolver), address(0), newTokenImpl));
        BridgedERC20V2[3] memory tokens = [a, b, c];
        for (uint256 i; i < tokens.length; ++i) {
            vm.expectRevert();
            IVersioned(address(tokens[i])).version();
        }

        // A single transaction of the vault owner, which touches none of the tokens.
        vm.record();
        vm.prank(deployer);
        tVault.upgradeTo(newVaultImpl);

        assertEq(tVault.implementation(), newTokenImpl);
        for (uint256 i; i < tokens.length; ++i) {
            _assertNoStorageWrites(address(tokens[i]));
            assertEq(IVersioned(address(tokens[i])).version(), 3);
            _assertIsBeaconProxyOf(address(tokens[i]), address(tVault));
        }

        // Every piece of per-token state survived.
        assertEq(_state(a), stateA, "state of A changed");
        assertEq(_state(b), stateB, "state of B changed");
        assertEq(_state(c), stateC, "state of C changed");

        // And it is still live state under the new implementation. Allowances and permit nonces:
        vm.prank(Bob);
        assertTrue(a.transferFrom(Alice, Bob, 10 ether));
        assertEq(a.balanceOf(Bob), 35 ether);
        _permit(a, Carol, 7 ether, 1);
        assertEq(a.allowance(Alice, Carol), 7 ether);
        assertEq(a.nonces(Alice), 2);

        // The pending owner of A can still accept.
        vm.prank(Frank);
        a.acceptOwnership();
        assertEq(a.owner(), Frank);

        // B is still paused, until its owner unpauses it.
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        b.transfer(Alice, 1);
        vm.prank(deployer);
        b.unpause();
        vm.prank(Bob);
        assertTrue(b.transfer(Alice, 1));
        assertEq(b.balanceOf(Alice), 1);

        // C still obeys its own owner only.
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        c.pause();
        vm.prank(Emma);
        c.pause();
        assertTrue(c.paused());

        // The vault keeps minting and burning a token that switched.
        assertEq(_bridgeIn(eTokenA, Alice, Alice, 1 ether), address(a));
        assertEq(a.totalSupply(), 101 ether);
        _deliver(_sendToEthereum(address(a), Alice, Alice, 2 ether));
        assertEq(eTokenA.balanceOf(Alice), 2 ether);
        vm.chainId(taikoChainId);
        assertEq(a.totalSupply(), 99 ether);
    }

    function test_upgradeTo_RevertWhen_CallerIsNotVaultOwner() public {
        // The token has an owner of its own, who is not the owner of the vault.
        BridgedERC20V2 btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        _transferTokenOwnership(address(btoken), Emma);

        address tokenImpl = tVault.implementation();
        address vaultImpl = tVault.impl();
        address newTokenImpl = address(new BridgedERC20V2_VersionedAs(address(tVault), 3));
        address newVaultImpl = address(new ERC20Vault(address(resolver), address(0), newTokenImpl));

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

        // Route 2: the implementation contracts themselves, which nobody owns and nobody can
        // initialize.
        vm.prank(Emma);
        vm.expectRevert("Function must be called through delegatecall");
        BridgedERC20V2(tokenImpl).upgradeTo(newTokenImpl);
        vm.prank(Emma);
        vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
        BridgedERC20V2(tokenImpl).init(Emma, address(eTokenA), ethereumChainId, 18, "X", "X");
        vm.prank(Emma);
        vm.expectRevert("Function must be called through delegatecall");
        ERC20Vault(vaultImpl).upgradeTo(newVaultImpl);
        vm.prank(Emma);
        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        ERC20Vault(vaultImpl).init(Emma);

        // Nothing moved.
        assertEq(tVault.implementation(), tokenImpl);
        assertEq(tVault.impl(), vaultImpl);
        vm.expectRevert();
        IVersioned(address(btoken)).version();

        // The vault owner is the only one who can change the implementation the vault provides,
        // also to a token it does not own. The owner of a token can only point that one token at
        // another beacon, see `BridgedTokenBeacon_upgradeBeaconTo.t.sol`.
        vm.prank(deployer);
        tVault.upgradeTo(newVaultImpl);
        assertEq(IVersioned(address(btoken)).version(), 3);
        assertEq(btoken.owner(), Emma);
    }

    // ---------------------------------------------------------------
    // Ownership stays per token
    // ---------------------------------------------------------------

    function test_transferOwnership_OfVaultLeavesExistingTokenOwnersUnchanged() public {
        BridgedERC20V2 a = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        BridgedERC20V2 b = BridgedERC20V2(_bridgeIn(eTokenB, Bob, Bob, 1_000_000));
        _transferTokenOwnership(address(b), Emma);

        // Step 1: nothing changes yet, also not for a token deployed in between.
        vm.prank(deployer);
        tVault.transferOwnership(Frank);
        assertEq(tVault.owner(), deployer);
        assertEq(tVault.pendingOwner(), Frank);
        address newVaultImpl = address(
            new ERC20Vault(
                address(resolver),
                address(0),
                address(new BridgedERC20V2_VersionedAs(address(tVault), 3))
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
        vm.prank(deployer);
        a.pause();
        assertTrue(a.paused());
        vm.prank(deployer);
        a.unpause();

        // A token deployed after the change is owned by the new vault owner.
        BridgedERC20V2 c = BridgedERC20V2(_bridgeIn(eTokenC, Carol, Carol, 7e8));
        assertEq(c.owner(), Frank);

        // The implementation the vault provides to all three is in the hands of the new vault
        // owner alone.
        vm.prank(deployer);
        vm.expectRevert(bytes(NOT_OWNER));
        tVault.upgradeTo(newVaultImpl);
        vm.prank(Frank);
        tVault.upgradeTo(newVaultImpl);
        assertEq(IVersioned(address(a)).version(), 3);
        assertEq(IVersioned(address(b)).version(), 3);
        assertEq(IVersioned(address(c)).version(), 3);
        assertEq(a.owner(), deployer);
        assertEq(b.owner(), Emma);
        assertEq(c.owner(), Frank);
    }

    function test_pause_ByTokenOwnerAffectsOnlyThatToken() public {
        BridgedERC20V2 a = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        BridgedERC20V2 b = BridgedERC20V2(_bridgeIn(eTokenB, Bob, Bob, 1_000_000));
        _transferTokenOwnership(address(a), Emma);

        // Owning a token gives no power over the vault.
        vm.prank(Emma);
        vm.expectRevert(bytes(NOT_OWNER));
        tVault.pause();

        vm.expectEmit();
        emit EssentialContract.Paused(Emma);
        vm.prank(Emma);
        a.pause();

        assertTrue(a.paused());
        assertFalse(b.paused());
        assertFalse(tVault.paused());

        // The paused token does not move; the other one does.
        vm.prank(Alice);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        a.transfer(Bob, 1 ether);
        vm.prank(Bob);
        assertTrue(b.transfer(Alice, 1000));
        assertEq(b.balanceOf(Alice), 1000);

        // The vault cannot mint the paused token: the message stays retriable. It still delivers
        // the other token.
        IBridge.Message memory message = _sendToTaiko(eTokenA, Alice, Alice, 5 ether);
        vm.chainId(taikoChainId);
        vm.prank(Alice);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertEq(a.totalSupply(), 100 ether);
        _bridgeIn(eTokenB, Bob, Bob, 500);
        assertEq(b.totalSupply(), 1_000_500);

        // Nor can it burn it.
        vm.startPrank(Alice);
        a.approve(address(tVault), 1 ether);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        tVault.sendToken(_op(ethereumChainId, Alice, address(a), 1 ether));
        vm.stopPrank();

        // Once its owner unpauses it, the pending message is delivered.
        vm.expectEmit();
        emit EssentialContract.Unpaused(Emma);
        vm.prank(Emma);
        a.unpause();
        assertFalse(a.paused());
        vm.prank(Alice);
        tBridge.retryMessage(message, false);
        assertEq(a.balanceOf(Alice), 105 ether);
    }

    // ---------------------------------------------------------------
    // Legacy bridged tokens: ERC-1967 proxies with their own implementation
    // ---------------------------------------------------------------

    function test_legacyToken_KeepsMintingAndBurningThroughVault() public {
        (BridgedERC20V2 legacy, address legacyImpl) = _deployLegacyToken();
        uint256 vaultNonce = vm.getNonce(address(tVault));

        // Inbound: the vault mints the legacy token and deploys nothing.
        assertEq(_bridgeIn(eTokenA, Alice, Alice, 100 ether), address(legacy));
        assertEq(vm.getNonce(address(tVault)), vaultNonce);
        assertEq(legacy.balanceOf(Alice), 100 ether);
        assertEq(legacy.totalSupply(), 100 ether);

        // Outbound: the vault burns it and the canonical tokens are released on Ethereum.
        _deliver(_sendToEthereum(address(legacy), Alice, Bob, 40 ether));
        assertEq(eTokenA.balanceOf(Bob), 40 ether);
        vm.chainId(taikoChainId);
        assertEq(legacy.balanceOf(Alice), 60 ether);
        assertEq(legacy.totalSupply(), 60 ether);

        // A recalled message mints it back.
        IBridge.Message memory sent = _sendToEthereum(address(legacy), Alice, Alice, 10 ether);
        _failDelivery(sent, eVault);
        tBridge.recallMessage(sent, "");
        assertEq(legacy.balanceOf(Alice), 60 ether);

        assertEq(legacy.impl(), legacyImpl);
    }

    function test_legacyToken_OwnerCanStillUpgradeItIndividually() public {
        (BridgedERC20V2 legacy, address legacyImpl) = _deployLegacyToken();
        _bridgeIn(eTokenA, Alice, Alice, 100 ether);
        BridgedERC20V2 fresh = BridgedERC20V2(_bridgeIn(eTokenB, Bob, Bob, 1_000_000));

        address originalTokenImpl = tVault.implementation();
        address newTokenImpl = address(new BridgedERC20V2_VersionedAs(address(tVault), 3));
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
        assertEq(IVersioned(address(legacy)).version(), 3);
        assertEq(legacy.balanceOf(Alice), 100 ether);
        assertEq(legacy.name(), "Token A");

        // From then on it stays there: the next vault upgrade moves the beacon proxy token only.
        _upgradeVault(originalTokenImpl);
        vm.expectRevert();
        IVersioned(address(fresh)).version();
        assertEq(IVersioned(address(legacy)).version(), 3);
        assertEq(legacy.impl(), newTokenImpl);

        // And it is still minted and burned through the vault.
        _bridgeIn(eTokenA, Alice, Alice, 1 ether);
        _sendToEthereum(address(legacy), Alice, Alice, 51 ether);
        assertEq(legacy.totalSupply(), 50 ether);
    }

    // ---------------------------------------------------------------
    // ERC20 specifics: permit, init2, migration
    // ---------------------------------------------------------------

    function test_permit_WorksOnBeaconProxyToken() public {
        BridgedERC20V2 btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));

        // The domain is the one of the token (the proxy), not of the shared implementation.
        bytes32 separator = _domainSeparator(address(btoken), "Token A", "1");
        assertEq(btoken.DOMAIN_SEPARATOR(), separator);

        vm.warp(block.timestamp + 90 days);
        _permit(btoken, Bob, 40 ether, 0);
        assertEq(btoken.allowance(Alice, Bob), 40 ether);
        assertEq(btoken.nonces(Alice), 1);

        vm.prank(Bob);
        assertTrue(btoken.transferFrom(Alice, Bob, 40 ether));
        assertEq(btoken.balanceOf(Bob), 40 ether);

        // The signature cannot be replayed.
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, separator, Bob, 40 ether, 0, block.timestamp + 1 hours);
        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        btoken.permit(Alice, Bob, 40 ether, block.timestamp + 1 hours, v, r, s);
    }

    function test_sendTokenWithPermit_BurnsBeaconProxyTokenWithoutApproval() public {
        BridgedERC20V2 btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(
            AlicePK, btoken.DOMAIN_SEPARATOR(), address(tVault), 40 ether, 0, deadline
        );
        ERC20Vault.BridgeTransferOp memory op =
            _op(ethereumChainId, Alice, address(btoken), 40 ether);

        assertEq(btoken.allowance(Alice, address(tVault)), 0);
        vm.prank(Alice);
        IBridge.Message memory message = tVault.sendTokenWithPermit(op, deadline, v, r, s);

        assertEq(btoken.balanceOf(Alice), 60 ether);
        assertEq(btoken.totalSupply(), 60 ether);
        assertEq(btoken.allowance(Alice, address(tVault)), 0);
        assertEq(btoken.nonces(Alice), 1);

        _deliver(message);
        assertEq(eTokenA.balanceOf(Alice), 40 ether);
    }

    /// @dev The new side of a migration is a token somebody else deployed and handed to the vault
    /// owner, here an ERC-1967 proxy over a `BridgedERC20V2`; the old side is the beacon proxy
    /// token the vault deployed.
    function test_changeBridgedToken_MigratesFromBeaconProxyToken() public {
        BridgedERC20V2 oldToken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        ERC20Vault.CanonicalERC20 memory ctoken = _canonical(eTokenA);
        BridgedERC20V2 newToken = BridgedERC20V2(
            address(
                new ERC1967Proxy(
                    address(new BridgedERC20V2(address(tVault))),
                    abi.encodeCall(
                        IBridgedERC20Initializable.init,
                        (Emma, address(eTokenA), ethereumChainId, 18, "TKA", "Token A")
                    )
                )
            )
        );
        vm.warp(block.timestamp + tVault.MIN_MIGRATION_DELAY());

        // The vault reaches `changeMigrationStatus` of the old token through its beacon proxy.
        vm.expectEmit();
        emit BridgedERC20.MigrationStatusChanged(address(newToken), false);
        vm.expectEmit();
        emit BridgedERC20.MigrationStatusChanged(address(oldToken), true);
        vm.expectEmit();
        emit ERC20Vault.BridgedTokenChanged(
            ethereumChainId,
            address(eTokenA),
            address(oldToken),
            address(newToken),
            "TKA",
            "Token A",
            18
        );
        vm.prank(deployer);
        address replaced = tVault.changeBridgedToken(ctoken, address(newToken));

        assertEq(replaced, address(oldToken));
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eTokenA)), address(newToken));
        (, address oldCanonical,,,) = tVault.bridgedToCanonical(address(oldToken));
        assertEq(oldCanonical, address(0));
        assertTrue(tVault.btokenDenylist(address(oldToken)));
        assertEq(oldToken.migratingAddress(), address(newToken));
        assertFalse(oldToken.migratingInbound());
        assertTrue(oldToken.isMigratingOut());
        assertEq(newToken.migratingAddress(), address(oldToken));
        assertTrue(newToken.migratingInbound());

        // A holder migrates by burning the old token, which mints the new one.
        vm.expectEmit();
        emit BridgedERC20.MigratedTo(address(newToken), Alice, 40 ether);
        vm.prank(Alice);
        oldToken.burn(40 ether);
        assertEq(oldToken.balanceOf(Alice), 60 ether);
        assertEq(oldToken.totalSupply(), 60 ether);
        assertEq(newToken.balanceOf(Alice), 40 ether);

        // The old token is no longer minted, by the vault or by its owner, nor bridged out.
        vm.prank(address(tVault));
        vm.expectRevert(BridgedERC20.BTOKEN_MINT_DISALLOWED.selector);
        oldToken.mint(Alice, 1);
        vm.prank(deployer);
        vm.expectRevert(BridgedERC20.BTOKEN_MINT_DISALLOWED.selector);
        oldToken.mint(Alice, 1);
        vm.startPrank(Alice);
        oldToken.approve(address(tVault), 1 ether);
        vm.expectRevert(ERC20Vault.VAULT_BTOKEN_BLACKLISTED.selector);
        tVault.sendToken(_op(ethereumChainId, Alice, address(oldToken), 1 ether));
        vm.stopPrank();

        // New deliveries mint the new token, which goes back out through the vault.
        assertEq(_bridgeIn(eTokenA, Bob, Bob, 5 ether), address(newToken));
        assertEq(newToken.balanceOf(Bob), 5 ether);
        _deliver(_sendToEthereum(address(newToken), Alice, Alice, 40 ether));
        assertEq(eTokenA.balanceOf(Alice), 40 ether);
        vm.chainId(taikoChainId);

        // The old token still follows the vault: a vault upgrade switches its implementation and
        // holders can still migrate. The new token, a proxy of its own, is not affected.
        _upgradeVault(address(new BridgedERC20V2_VersionedAs(address(tVault), 3)));
        assertEq(IVersioned(address(oldToken)).version(), 3);
        vm.expectRevert();
        IVersioned(address(newToken)).version();
        vm.prank(Alice);
        oldToken.burn(60 ether);
        assertEq(oldToken.totalSupply(), 0);
        assertEq(newToken.balanceOf(Alice), 60 ether);
    }

    /// @dev `DeployProtocolOnL1` builds the ERC20Vault with the plain `BridgedERC20`. Switching
    /// such a vault to `BridgedERC20V2` cannot run `init2()` on its tokens: they stay at
    /// initializer version 1 with an EIP-712 domain that has no name and no version, until
    /// somebody calls the permissionless `init2()` on each of them.
    function test_upgradeTo_FromBridgedERC20ToV2LeavesInit2ToBeCalledPerToken() public {
        vm.chainId(taikoChainId);
        address v2Impl = tVault.implementation();
        _upgradeVault(address(new BridgedERC20(address(tVault))));

        // Deployed and initialized under the plain `BridgedERC20`.
        BridgedERC20V2 btoken = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        assertEq(_initializedVersion(address(btoken)), 1);
        vm.expectRevert();
        btoken.DOMAIN_SEPARATOR();

        _upgradeVault(v2Impl);

        // The token state is intact and nobody can initialize the token again.
        assertEq(btoken.balanceOf(Alice), 100 ether);
        assertEq(btoken.name(), "Token A");
        assertEq(btoken.owner(), deployer);
        assertEq(btoken.nonces(Alice), 0);
        assertEq(_initializedVersion(address(btoken)), 1);
        vm.prank(Emma);
        vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
        btoken.init(Emma, address(eTokenA), ethereumChainId, 18, "TKA", "Token A");

        // But `permit` runs on a domain without name and version: a permit signed for the token
        // by its name is rejected.
        bytes32 expected = _domainSeparator(address(btoken), "Token A", "1");
        assertEq(btoken.DOMAIN_SEPARATOR(), _domainSeparator(address(btoken), "", ""));
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(AlicePK, expected, Bob, 1 ether, 0, deadline);
        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        btoken.permit(Alice, Bob, 1 ether, deadline, v, r, s);

        // Anybody can complete the switch of a token.
        vm.prank(Emma);
        btoken.init2();
        assertEq(_initializedVersion(address(btoken)), 2);
        assertEq(btoken.DOMAIN_SEPARATOR(), expected);
        assertEq(btoken.owner(), deployer);
        btoken.permit(Alice, Bob, 1 ether, deadline, v, r, s);
        assertEq(btoken.allowance(Alice, Bob), 1 ether);

        vm.expectRevert(bytes(ALREADY_INITIALIZED));
        btoken.init2();
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Deploys a legacy bridged token for `eTokenA`: an ERC-1967 proxy over an implementation
    /// of its own, the way the vault deployed bridged tokens before it became a beacon.
    function _deployLegacyToken() private returns (BridgedERC20V2 legacy_, address legacyImpl_) {
        vm.chainId(taikoChainId);
        legacyImpl_ = address(new BridgedERC20V2(address(tVault)));
        legacy_ = BridgedERC20V2(_deployLegacyBridgedToken(eTokenA, legacyImpl_));
    }

    /// @dev Bridges in three tokens and gives each of them state of every kind a bridged ERC20
    /// holds: balances, allowances, a used permit nonce, a pending owner (A), a pause (B) and an
    /// owner that is not the vault owner (C).
    function _deployThreeTokensWithState()
        private
        returns (BridgedERC20V2 a_, BridgedERC20V2 b_, BridgedERC20V2 c_)
    {
        a_ = BridgedERC20V2(_bridgeIn(eTokenA, Alice, Alice, 100 ether));
        b_ = BridgedERC20V2(_bridgeIn(eTokenB, Bob, Bob, 5_000_000));
        c_ = BridgedERC20V2(_bridgeIn(eTokenC, Carol, Carol, 7e8));

        vm.prank(Alice);
        assertTrue(a_.transfer(Bob, 25 ether));
        vm.prank(Alice);
        a_.approve(Bob, 10 ether);
        _permit(a_, Carol, 3 ether, 0);
        vm.prank(deployer);
        a_.transferOwnership(Frank);

        vm.prank(Bob);
        assertTrue(b_.transfer(Carol, 1_000_000));
        vm.prank(deployer);
        b_.pause();

        _transferTokenOwnership(address(c_), Emma);
        vm.prank(Carol);
        assertTrue(c_.transfer(Alice, 1e8));
    }

    /// @dev Alice permits `_spender` to spend `_value` of `_token`, with a signature anybody can
    /// submit.
    function _permit(
        BridgedERC20V2 _token,
        address _spender,
        uint256 _value,
        uint256 _nonce
    )
        private
    {
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, _token.DOMAIN_SEPARATOR(), _spender, _value, _nonce, deadline);
        _token.permit(Alice, _spender, _value, deadline, v, r, s);
    }

    /// @dev Everything a `BridgedERC20V2` holds that this test can observe.
    function _state(BridgedERC20V2 _token) private view returns (bytes memory) {
        (address srcToken, uint256 srcChainId) = _token.canonical();
        return bytes.concat(
            abi.encode(_token.name(), _token.symbol(), _token.decimals(), srcToken, srcChainId),
            abi.encode(_token.owner(), _token.pendingOwner(), _token.paused()),
            abi.encode(
                _token.totalSupply(),
                _token.balanceOf(Alice),
                _token.balanceOf(Bob),
                _token.balanceOf(Carol)
            ),
            abi.encode(
                _token.allowance(Alice, Bob),
                _token.allowance(Alice, Carol),
                _token.nonces(Alice),
                _token.DOMAIN_SEPARATOR()
            ),
            abi.encode(
                _token.migratingAddress(),
                _token.migratingInbound(),
                _initializedVersion(address(_token))
            )
        );
    }
}
