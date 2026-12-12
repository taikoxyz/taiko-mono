// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedERC20,
    BridgedERC20V2,
    ERC1967Proxy,
    ERC20Vault,
    EssentialContract,
    IBridge,
    IBridgedERC20Initializable,
    IERC20
} from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC20Kit,
    ForwarderERC20V1Kit,
    ForwarderERC20V2Kit
} from "./BridgedTokenForwarder.h.sol";
import { LibBridgedToken } from "src/shared/vault/LibBridgedToken.sol";

/// @dev A legacy ERC20 that moved to the forwarder, used the way a bridged ERC20 is used: bridged
/// in and out through the real vaults and bridges, transferred, approved, permitted, paused,
/// migrated to another bridged token. The token runs `BridgedERC20V2`, which the vault names,
/// through the forwarder.
/// @dev Every test starts from the token `_deployForwardedToken(0)` returns: the bridged token of
/// token A, owned by the vault owner, of which Alice holds 75 ether and Bob 25 ether, with an
/// allowance of 10 ether from Alice to Bob.
abstract contract ForwardedERC20Tests is ForwarderERC20Kit {
    // ---------------------------------------------------------------
    // Bridging in and out through the vault
    // ---------------------------------------------------------------

    function test_mint_VaultMintsForwardedTokenWhenMessageIsDelivered() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        uint256 vaultNonce = vm.getNonce(address(tVault));

        IBridge.Message memory message = _sendToTaiko(eTokenA, Emma, Emma, 40 ether);
        bytes32 msgHash = eBridge.hashMessage(message);

        // The vault mints the token it has for the canonical token; the event comes from the
        // token, not from the forwarder or the implementation.
        vm.expectEmit(address(token));
        emit IERC20.Transfer(address(0), Emma, 40 ether);
        vm.expectEmit(address(tVault));
        emit ERC20Vault.TokenReceived(
            msgHash, Emma, Emma, ethereumChainId, address(eTokenA), address(token), 40 ether
        );
        _deliver(message);

        // It deployed nothing.
        assertEq(vm.getNonce(address(tVault)), vaultNonce, "the vault deployed a token");
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eTokenA)), address(token));
        assertEq(token.balanceOf(Emma), 40 ether);
        assertEq(token.totalSupply(), 140 ether);
        _assertIsForwardedBy(address(token), forwarder);
    }

    function test_burn_VaultBurnsForwardedTokenWhenItIsBridgedOut() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        vm.prank(Alice);
        token.approve(address(tVault), 20 ether);

        // The vault pulls the tokens and burns them, as it does with every bridged token.
        vm.expectEmit(address(token));
        emit IERC20.Transfer(Alice, address(tVault), 20 ether);
        vm.expectEmit(address(token));
        emit IERC20.Transfer(address(tVault), address(0), 20 ether);
        vm.prank(Alice);
        IBridge.Message memory message =
            tVault.sendToken(_transferOp(address(token), David, 20 ether));

        assertEq(token.balanceOf(Alice), 55 ether);
        assertEq(token.balanceOf(address(tVault)), 0);
        assertEq(token.totalSupply(), 80 ether);
        assertEq(token.allowance(Alice, address(tVault)), 0);

        // The canonical tokens are released on Ethereum.
        _deliver(message);
        assertEq(eTokenA.balanceOf(David), 20 ether);
        assertEq(eTokenA.balanceOf(address(eVault)), 80 ether);
    }

    function test_mint_VaultMintsForwardedTokenBackWhenMessageIsRecalled() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        IBridge.Message memory sent = _sendToEthereum(address(token), Alice, Alice, 30 ether);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(token.balanceOf(Alice), 45 ether);
        assertEq(token.totalSupply(), 70 ether);

        // The delivery fails for good on Ethereum, so nothing is released there...
        _failDelivery(sent, eVault);
        assertEq(eTokenA.balanceOf(Alice), 0);

        // ...and the recall mints the burned tokens back to their sender.
        vm.expectEmit(address(token));
        emit IERC20.Transfer(address(0), Alice, 30 ether);
        vm.expectEmit(address(tVault));
        emit ERC20Vault.TokenReleased(msgHash, Alice, address(eTokenA), address(token), 30 ether);
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(token.balanceOf(Alice), 75 ether);
        assertEq(token.totalSupply(), 100 ether);
    }

    function test_sendTokenWithPermit_BridgesForwardedTokenOutWithoutApproval() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        uint256 nonce = token.nonces(Alice);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(
            AlicePK, token.DOMAIN_SEPARATOR(), address(tVault), 40 ether, nonce, deadline
        );
        ERC20Vault.BridgeTransferOp memory op = _transferOp(address(token), Alice, 40 ether);

        // The vault calls `permit` of the token, which only a `BridgedERC20V2` has.
        assertEq(token.allowance(Alice, address(tVault)), 0);
        vm.prank(Alice);
        IBridge.Message memory message = tVault.sendTokenWithPermit(op, deadline, v, r, s);

        assertEq(token.balanceOf(Alice), 35 ether);
        assertEq(token.totalSupply(), 60 ether);
        assertEq(token.allowance(Alice, address(tVault)), 0);
        assertEq(token.nonces(Alice), nonce + 1);

        _deliver(message);
        assertEq(eTokenA.balanceOf(Alice), 40 ether);
    }

    // ---------------------------------------------------------------
    // transfer, approve, transferFrom
    // ---------------------------------------------------------------

    function test_transfer_MovesBalanceOfForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit IERC20.Transfer(Alice, Carol, 5 ether);
        vm.prank(Alice);
        assertTrue(token.transfer(Carol, 5 ether));

        assertEq(token.balanceOf(Alice), 70 ether);
        assertEq(token.balanceOf(Carol), 5 ether);
        assertEq(token.totalSupply(), 100 ether);

        // The whole balance, and nothing.
        vm.prank(Carol);
        assertTrue(token.transfer(Bob, 5 ether));
        vm.prank(Carol);
        assertTrue(token.transfer(Bob, 0));
        assertEq(token.balanceOf(Carol), 0);
        assertEq(token.balanceOf(Bob), 30 ether);
    }

    function test_transfer_RevertWhen_ForwardedTokenRefusesIt() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        // The custom error of a library the implementation uses: `address(this)` in the
        // implementation is the token.
        vm.prank(Alice);
        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_TO_ADDR.selector);
        token.transfer(address(token), 1 ether);

        // The revert strings of OpenZeppelin's ERC20.
        vm.prank(Bob);
        vm.expectRevert("ERC20: transfer amount exceeds balance");
        token.transfer(Alice, 25 ether + 1);
        vm.prank(Alice);
        vm.expectRevert("ERC20: transfer to the zero address");
        token.transfer(address(0), 1 ether);

        assertEq(token.balanceOf(Alice), 75 ether);
        assertEq(token.balanceOf(Bob), 25 ether);
    }

    function test_approve_SetsAllowanceOfForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit IERC20.Approval(Bob, Carol, 7 ether);
        vm.prank(Bob);
        assertTrue(token.approve(Carol, 7 ether));
        assertEq(token.allowance(Bob, Carol), 7 ether);
        // An allowance is that of one holder for one spender.
        assertEq(token.allowance(Carol, Bob), 0);
        assertEq(token.allowance(Alice, Bob), 10 ether);

        vm.prank(Bob);
        assertTrue(token.increaseAllowance(Carol, 2 ether));
        assertEq(token.allowance(Bob, Carol), 9 ether);
        vm.prank(Bob);
        assertTrue(token.decreaseAllowance(Carol, 9 ether));
        assertEq(token.allowance(Bob, Carol), 0);

        vm.prank(Bob);
        vm.expectRevert("ERC20: decreased allowance below zero");
        token.decreaseAllowance(Carol, 1);
    }

    function test_transferFrom_SpendsAllowanceOfForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit IERC20.Approval(Alice, Bob, 6 ether);
        vm.expectEmit(address(token));
        emit IERC20.Transfer(Alice, Carol, 4 ether);
        vm.prank(Bob);
        assertTrue(token.transferFrom(Alice, Carol, 4 ether));

        assertEq(token.allowance(Alice, Bob), 6 ether);
        assertEq(token.balanceOf(Alice), 71 ether);
        assertEq(token.balanceOf(Carol), 4 ether);

        // An unlimited allowance is not spent.
        vm.prank(Alice);
        token.approve(Bob, type(uint256).max);
        vm.prank(Bob);
        assertTrue(token.transferFrom(Alice, Carol, 1 ether));
        assertEq(token.allowance(Alice, Bob), type(uint256).max);
    }

    function test_transferFrom_RevertWhen_AllowanceOfForwardedTokenIsInsufficient() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        vm.prank(Bob);
        vm.expectRevert("ERC20: insufficient allowance");
        token.transferFrom(Alice, Bob, 10 ether + 1);

        // Somebody Alice never approved, the vault and the owner of the token included.
        address[3] memory spenders = [Emma, address(tVault), deployer];
        for (uint256 i; i < spenders.length; ++i) {
            vm.prank(spenders[i]);
            vm.expectRevert("ERC20: insufficient allowance");
            token.transferFrom(Alice, spenders[i], 1);
        }

        assertEq(token.balanceOf(Alice), 75 ether);
        assertEq(token.allowance(Alice, Bob), 10 ether);
    }

    function test_decimals_ForwardedTokenReportsWhatItWasInitializedWith() public {
        BridgedERC20V2 a = BridgedERC20V2(_deployForwardedToken(0));
        BridgedERC20V2 b = BridgedERC20V2(_deployForwardedToken(1));

        // Two tokens share one forwarder and one implementation, and nothing else.
        assertEq(a.name(), "Token A");
        assertEq(a.symbol(), "TKA");
        assertEq(a.decimals(), 18);
        assertEq(a.srcToken(), address(eTokenA));
        assertEq(b.name(), "Token B");
        assertEq(b.symbol(), "TKB");
        assertEq(b.decimals(), 6);
        assertEq(b.srcToken(), address(eTokenB));
        assertEq(b.srcChainId(), ethereumChainId);
        assertEq(b.erc20Vault(), address(tVault));

        vm.prank(Alice);
        assertTrue(a.transfer(Carol, 5 ether));
        assertEq(a.balanceOf(Carol), 5 ether);
        assertEq(b.balanceOf(Carol), 0);
        assertEq(b.balanceOf(Alice), 75 ether);
    }

    // ---------------------------------------------------------------
    // permit
    // ---------------------------------------------------------------

    function test_permit_SetsAllowanceOfForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        uint256 nonce = token.nonces(Alice);
        uint256 deadline = block.timestamp + 1 hours;

        // The domain names the token: neither the forwarder nor the implementation.
        assertEq(token.DOMAIN_SEPARATOR(), _domainSeparator(address(token), "Token A", "1"));
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, token.DOMAIN_SEPARATOR(), Emma, 8 ether, nonce, deadline);

        // Anybody submits the signature.
        vm.expectEmit(address(token));
        emit IERC20.Approval(Alice, Emma, 8 ether);
        vm.prank(Frank);
        token.permit(Alice, Emma, 8 ether, deadline, v, r, s);

        assertEq(token.allowance(Alice, Emma), 8 ether);
        assertEq(token.nonces(Alice), nonce + 1);
        vm.prank(Emma);
        assertTrue(token.transferFrom(Alice, Emma, 8 ether));
        assertEq(token.balanceOf(Emma), 8 ether);
    }

    function test_permit_RevertWhen_SignatureIsReplayedOnForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        uint256 nonce = token.nonces(Alice);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, token.DOMAIN_SEPARATOR(), Emma, 8 ether, nonce, deadline);

        token.permit(Alice, Emma, 8 ether, deadline, v, r, s);
        vm.prank(Alice);
        token.approve(Emma, 0);

        // The nonce lives in the token and was used.
        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        token.permit(Alice, Emma, 8 ether, deadline, v, r, s);
        assertEq(token.allowance(Alice, Emma), 0);
        assertEq(token.nonces(Alice), nonce + 1);
    }

    function test_permit_RevertWhen_DeadlineHasPassedOnForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        uint256 nonce = token.nonces(Alice);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, token.DOMAIN_SEPARATOR(), Emma, 8 ether, nonce, deadline);

        vm.warp(deadline + 1);
        vm.expectRevert(BridgedERC20V2.BTOKEN_DEADLINE_EXPIRED.selector);
        token.permit(Alice, Emma, 8 ether, deadline, v, r, s);

        // Still good at the deadline itself.
        vm.warp(deadline);
        token.permit(Alice, Emma, 8 ether, deadline, v, r, s);
        assertEq(token.allowance(Alice, Emma), 8 ether);
    }

    /// @dev Two tokens behind one forwarder run the same code at the same two addresses, and are
    /// still two EIP-712 domains.
    function test_permit_RevertWhen_SignedForAnotherTokenOfSameForwarder() public {
        BridgedERC20V2 a = BridgedERC20V2(_deployForwardedToken(0));
        BridgedERC20V2 b = BridgedERC20V2(_deployForwardedToken(1));
        assertEq(a.nonces(Alice), b.nonces(Alice));
        assertTrue(a.DOMAIN_SEPARATOR() != b.DOMAIN_SEPARATOR());

        uint256 nonce = a.nonces(Alice);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) =
            _signPermit(AlicePK, a.DOMAIN_SEPARATOR(), Emma, 1 ether, nonce, deadline);

        vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
        b.permit(Alice, Emma, 1 ether, deadline, v, r, s);

        a.permit(Alice, Emma, 1 ether, deadline, v, r, s);
        assertEq(a.allowance(Alice, Emma), 1 ether);
        assertEq(b.allowance(Alice, Emma), 0);
    }

    // ---------------------------------------------------------------
    // pause, unpause
    // ---------------------------------------------------------------

    function test_pause_StopsForwardedTokenUntilItsOwnerUnpauses() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit EssentialContract.Paused(deployer);
        vm.prank(deployer);
        token.pause();
        assertTrue(token.paused());

        // Nothing moves, whoever asks.
        vm.prank(Alice);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.transfer(Bob, 1 ether);
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.transferFrom(Alice, Bob, 1 ether);
        vm.prank(address(tVault));
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.mint(Alice, 1 ether);
        vm.prank(deployer);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.burn(0);

        // The vault cannot mint the token for a message, which stays retriable...
        IBridge.Message memory message = _sendToTaiko(eTokenA, Emma, Emma, 5 ether);
        vm.chainId(taikoChainId);
        vm.prank(Emma);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertEq(token.totalSupply(), 100 ether);

        // ...nor burn it.
        ERC20Vault.BridgeTransferOp memory op = _transferOp(address(token), Alice, 1 ether);
        vm.startPrank(Alice);
        token.approve(address(tVault), 1 ether);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        tVault.sendToken(op);
        vm.stopPrank();

        // Once the owner of the token unpauses it, the pending message is delivered.
        vm.expectEmit(address(token));
        emit EssentialContract.Unpaused(deployer);
        vm.prank(deployer);
        token.unpause();
        assertFalse(token.paused());
        vm.prank(Emma);
        tBridge.retryMessage(message, false);
        assertEq(token.balanceOf(Emma), 5 ether);
        assertEq(token.totalSupply(), 105 ether);
    }

    function test_pause_RevertWhen_CallerIsNotOwnerOfForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        _transferTokenOwnership(address(token), Emma);

        // The vault owner, the vault, the bridge, a holder and the forwarder.
        address[5] memory callers =
            [deployer, address(tVault), address(tBridge), Alice, address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            token.pause();
        }
        assertFalse(token.paused());

        vm.prank(Emma);
        token.pause();
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            token.unpause();
        }
        assertTrue(token.paused());

        // What is paused is the token, not the other token of the forwarder.
        BridgedERC20V2 other = BridgedERC20V2(_deployForwardedToken(1));
        assertFalse(other.paused());
        vm.prank(Alice);
        assertTrue(other.transfer(Bob, 1 ether));
    }

    // ---------------------------------------------------------------
    // mint, burn
    // ---------------------------------------------------------------

    function test_mint_RevertWhen_CallerIsNeitherVaultNorOwnerOfForwardedToken() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        _transferTokenOwnership(address(token), Emma);

        // A holder, the vault owner, the bridge and the forwarder.
        address[4] memory callers = [Alice, deployer, address(tBridge), address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            token.mint(callers[i], 1 ether);
            vm.prank(callers[i]);
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            token.burn(1);
        }
        assertEq(token.totalSupply(), 100 ether);
        assertEq(token.balanceOf(Alice), 75 ether);

        // The vault the implementation is bound to and the owner of the token mint and burn.
        vm.prank(address(tVault));
        token.mint(Emma, 2 ether);
        vm.prank(Emma);
        token.mint(Emma, 1 ether);
        assertEq(token.totalSupply(), 103 ether);
        vm.prank(Emma);
        token.burn(3 ether);
        assertEq(token.totalSupply(), 100 ether);

        // Only what they hold themselves.
        vm.prank(address(tVault));
        vm.expectRevert("ERC20: burn amount exceeds balance");
        token.burn(1);
    }

    // ---------------------------------------------------------------
    // init, init2
    // ---------------------------------------------------------------

    function test_init_RevertWhen_ForwardedTokenIsInitializedAgain() public {
        BridgedERC20V2 token = BridgedERC20V2(_deployForwardedToken(0));
        bytes memory state = _state(address(token));
        assertEq(_initializedVersion(address(token)), 2);

        // A stranger, the owner of the token and the vault.
        address[3] memory callers = [Frank, deployer, address(tVault)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(BridgedERC20V2.BTOKEN_ALREADY_INITIALIZED.selector);
            token.init(callers[i], address(eTokenB), ethereumChainId, 6, "EVIL", "Evil");
            vm.prank(callers[i]);
            vm.expectRevert(bytes(ALREADY_INITIALIZED));
            token.init2();
        }

        assertEq(_state(address(token)), state);
        assertEq(token.owner(), deployer);
        assertEq(token.DOMAIN_SEPARATOR(), _domainSeparator(address(token), "Token A", "1"));
    }

    // ---------------------------------------------------------------
    // changeMigrationStatus: the vault replaces one bridged token with another
    // ---------------------------------------------------------------

    function test_changeMigrationStatus_ForwardedTokenMigratesOutToNewToken() public {
        BridgedERC20V2 oldToken = BridgedERC20V2(_deployForwardedToken(0));
        BridgedERC20V2 newToken =
            _deployUnregisteredToken(address(new BridgedERC20V2(address(tVault))), Emma);
        ERC20Vault.CanonicalERC20 memory ctoken = _canonical(eTokenA);
        vm.warp(block.timestamp + tVault.MIN_MIGRATION_DELAY());

        // The vault asks the old token whether it can migrate, with a capped amount of gas, and
        // tells it to: both calls go through the forwarder.
        vm.expectEmit(address(oldToken));
        emit BridgedERC20.MigrationStatusChanged(address(newToken), false);
        vm.expectEmit(address(newToken));
        emit BridgedERC20.MigrationStatusChanged(address(oldToken), true);
        vm.prank(deployer);
        address replaced = tVault.changeBridgedToken(ctoken, address(newToken));

        assertEq(replaced, address(oldToken));
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eTokenA)), address(newToken));
        assertTrue(tVault.btokenDenylist(address(oldToken)));
        assertEq(oldToken.migratingAddress(), address(newToken));
        assertFalse(oldToken.migratingInbound());
        assertTrue(oldToken.isMigratingOut());
        assertEq(newToken.migratingAddress(), address(oldToken));
        assertTrue(newToken.migratingInbound());

        // A holder migrates by burning the old token, which mints the new one.
        vm.expectEmit(address(oldToken));
        emit BridgedERC20.MigratedTo(address(newToken), Alice, 40 ether);
        vm.expectEmit(address(newToken));
        emit BridgedERC20.MigratedFrom(address(oldToken), Alice, 40 ether);
        vm.prank(Alice);
        oldToken.burn(40 ether);
        assertEq(oldToken.balanceOf(Alice), 35 ether);
        assertEq(oldToken.totalSupply(), 60 ether);
        assertEq(newToken.balanceOf(Alice), 40 ether);

        // The old token is no longer minted, by the vault or by its owner.
        vm.prank(address(tVault));
        vm.expectRevert(BridgedERC20.BTOKEN_MINT_DISALLOWED.selector);
        oldToken.mint(Alice, 1);
        vm.prank(deployer);
        vm.expectRevert(BridgedERC20.BTOKEN_MINT_DISALLOWED.selector);
        oldToken.mint(Alice, 1);

        // New deliveries mint the new token. The old one stays where it is, behind the forwarder.
        assertEq(_bridgeIn(eTokenA, Emma, Emma, 5 ether), address(newToken));
        assertEq(newToken.balanceOf(Emma), 5 ether);
        _assertIsForwardedBy(address(oldToken), forwarder);
        vm.prank(Alice);
        assertTrue(oldToken.transfer(Bob, 1 ether));
    }

    /// @dev The new side of a migration is a token somebody else deployed and handed to the vault
    /// owner. Here it is an ERC-1967 proxy that moved to the forwarder before the vault adopted
    /// it; the old side is the beacon proxy token the vault deployed.
    function test_changeMigrationStatus_ForwardedTokenTakesOverFromBeaconProxyToken() public {
        BridgedERC20V2 oldToken = BridgedERC20V2(_bridgeInToken(0));
        _assertIsBeaconProxyOf(address(oldToken), address(tVault));
        BridgedERC20V2 newToken = _deployUnregisteredToken(_newLegacyImpl(), deployer);
        _migrateAs(deployer, address(newToken), address(forwarder));
        _assertIsForwardedBy(address(newToken), forwarder);
        ERC20Vault.CanonicalERC20 memory ctoken = _canonical(eTokenA);
        vm.warp(block.timestamp + tVault.MIN_MIGRATION_DELAY());

        vm.expectEmit(address(oldToken));
        emit BridgedERC20.MigrationStatusChanged(address(newToken), false);
        vm.expectEmit(address(newToken));
        emit BridgedERC20.MigrationStatusChanged(address(oldToken), true);
        vm.prank(deployer);
        tVault.changeBridgedToken(ctoken, address(newToken));

        assertEq(newToken.migratingAddress(), address(oldToken));
        assertTrue(newToken.migratingInbound());
        assertFalse(newToken.isMigratingOut());

        // The old token mints the forwarded token for a holder who migrates. Nobody else but the
        // vault and the owner does.
        vm.expectEmit(address(newToken));
        emit BridgedERC20.MigratedFrom(address(oldToken), Alice, 40 ether);
        vm.prank(Alice);
        oldToken.burn(40 ether);
        assertEq(newToken.balanceOf(Alice), 40 ether);
        assertEq(newToken.totalSupply(), 40 ether);
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        newToken.mint(Bob, 1);

        // From now on the vault mints and burns the forwarded token.
        _mintAndBurnThroughVault(address(newToken));
    }

    /// @dev A legacy token that is being replaced when it moves to the forwarder is still being
    /// replaced afterwards.
    function test_upgradeTo_PreservesMigrationStatusOfLegacyToken() public {
        address legacy = _deployLegacyToken(0);
        assertEq(_bridgeInToken(0), legacy);
        BridgedERC20V2 newToken =
            _deployUnregisteredToken(address(new BridgedERC20V2(address(tVault))), Emma);
        ERC20Vault.CanonicalERC20 memory ctoken = _canonical(eTokenA);
        vm.warp(block.timestamp + tVault.MIN_MIGRATION_DELAY());
        vm.prank(deployer);
        tVault.changeBridgedToken(ctoken, address(newToken));
        assertTrue(BridgedERC20(legacy).isMigratingOut());
        bytes memory state = _state(legacy);

        _migrateAs(deployer, legacy, address(forwarder));

        _assertIsForwardedBy(legacy, forwarder);
        assertEq(_state(legacy), state);
        assertEq(BridgedERC20(legacy).migratingAddress(), address(newToken));
        assertTrue(BridgedERC20(legacy).isMigratingOut());
        vm.prank(Alice);
        BridgedERC20(legacy).burn(10 ether);
        assertEq(newToken.balanceOf(Alice), 10 ether);
        assertEq(BridgedERC20(legacy).balanceOf(Alice), 65 ether);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev The operation that bridges `_amount` of the bridged token `_token` out to `_to` on
    /// Ethereum.
    function _transferOp(
        address _token,
        address _to,
        uint256 _amount
    )
        internal
        view
        returns (ERC20Vault.BridgeTransferOp memory)
    {
        return ERC20Vault.BridgeTransferOp({
            destChainId: ethereumChainId,
            destOwner: _to,
            to: _to,
            fee: 0,
            token: _token,
            gasLimit: 0,
            amount: _amount
        });
    }

    /// @dev Deploys a bridged token of token A the vault does not know: an ERC-1967 proxy over
    /// `_impl`, owned by `_owner`.
    function _deployUnregisteredToken(
        address _impl,
        address _owner
    )
        internal
        returns (BridgedERC20V2)
    {
        vm.chainId(taikoChainId);
        return BridgedERC20V2(
            address(
                new ERC1967Proxy(
                    _impl,
                    abi.encodeCall(
                        IBridgedERC20Initializable.init,
                        (_owner, address(eTokenA), ethereumChainId, 18, "TKA", "Token A")
                    )
                )
            )
        );
    }
}

/// @dev `ForwardedERC20Tests` for a legacy ERC20 that ran the plain `BridgedERC20` before it
/// moved.
contract TestBridgedTokenForwarder_erc20_V1 is ForwarderERC20V1Kit, ForwardedERC20Tests { }

/// @dev `ForwardedERC20Tests` for a legacy ERC20 that ran `BridgedERC20V2` before it moved.
contract TestBridgedTokenForwarder_erc20_V2 is ForwarderERC20V2Kit, ForwardedERC20Tests {
    function _bridgeInToken(uint256 _index)
        internal
        override(ForwarderERC20Kit, ForwarderERC20V2Kit)
        returns (address)
    {
        return ForwarderERC20V2Kit._bridgeInToken(_index);
    }

    function _state(address _token)
        internal
        view
        override(ForwarderERC20Kit, ForwarderERC20V2Kit)
        returns (bytes memory)
    {
        return ForwarderERC20V2Kit._state(_token);
    }
}
