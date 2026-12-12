// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BaseNFTVault,
    BridgedERC721,
    EssentialContract,
    IBridge,
    IERC721
} from "./BridgedTokenBeacon.h.sol";
import { ForwarderERC721Kit } from "./BridgedTokenForwarder.h.sol";
import { IERC721Receiver } from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";
import { LibBridgedToken } from "src/shared/vault/LibBridgedToken.sol";

/// @dev A contract that accepts ERC721 tokens and keeps what it was told about the last one.
contract ERC721ReceiverRecordingCalls is IERC721Receiver {
    uint256 public calls;
    address public token;
    address public operator;
    address public from;
    uint256 public tokenId;
    bytes public data;

    function onERC721Received(
        address _operator,
        address _from,
        uint256 _tokenId,
        bytes calldata _data
    )
        external
        returns (bytes4)
    {
        ++calls;
        token = msg.sender;
        operator = _operator;
        from = _from;
        tokenId = _tokenId;
        data = _data;
        return IERC721Receiver.onERC721Received.selector;
    }
}

/// @dev A contract that refuses ERC721 tokens with an error of its own.
contract ERC721ReceiverRefusingTokens is IERC721Receiver {
    error TOKEN_REFUSED(uint256 tokenId);

    function onERC721Received(
        address,
        address,
        uint256 _tokenId,
        bytes calldata
    )
        external
        pure
        returns (bytes4)
    {
        revert TOKEN_REFUSED(_tokenId);
    }
}

/// @dev A legacy ERC721 that moved to the forwarder, used the way a bridged ERC721 is used:
/// bridged in and out through the real vaults and bridges, transferred, approved, handed to
/// contracts, paused. The token runs the `BridgedERC721` the vault names, through the forwarder.
/// @dev Every test starts from the token `_deployForwardedToken(0)` returns: the bridged token of
/// collection A, owned by the vault owner. Alice holds the token ids 1 and 2, Bob holds 3. Carol
/// is approved for 1 and is an operator of Bob.
contract TestBridgedTokenForwarder_erc721 is ForwarderERC721Kit {
    // ---------------------------------------------------------------
    // Bridging in and out through the vault
    // ---------------------------------------------------------------

    function test_mint_VaultMintsForwardedTokenWhenMessageIsDelivered() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));
        uint256 vaultNonce = vm.getNonce(address(tVault));
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 10;
        tokenIds[1] = 11;

        IBridge.Message memory message = _sendToTaiko(eNftA, Emma, Emma, tokenIds);
        bytes32 msgHash = eBridge.hashMessage(message);

        // The vault mints the token it has for the collection; the events come from the token,
        // not from the forwarder or the implementation.
        vm.expectEmit(address(token));
        emit IERC721.Transfer(address(0), Emma, 10);
        vm.expectEmit(address(token));
        emit IERC721.Transfer(address(0), Emma, 11);
        vm.expectEmit(address(tVault));
        emit BaseNFTVault.TokenReceived(
            msgHash,
            Emma,
            Emma,
            ethereumChainId,
            address(eNftA),
            address(token),
            tokenIds,
            new uint256[](2)
        );
        _deliver(message);

        // It deployed nothing.
        assertEq(vm.getNonce(address(tVault)), vaultNonce, "the vault deployed a token");
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eNftA)), address(token));
        assertEq(token.ownerOf(10), Emma);
        assertEq(token.ownerOf(11), Emma);
        assertEq(token.balanceOf(Emma), 2);
        assertEq(eNftA.ownerOf(10), address(eVault));
        _assertIsForwardedBy(address(token), forwarder);
    }

    /// @dev The vault mints with `_safeMint`, which asks a contract whether it takes the token.
    function test_mint_VaultMintsForwardedTokenToContractThatAcceptsIt() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));
        ERC721ReceiverRecordingCalls receiver = new ERC721ReceiverRecordingCalls();

        _deliver(_sendToTaiko(eNftA, Emma, address(receiver), _toArray(10)));

        // The receiver is called by the token and told that the vault minted.
        assertEq(token.ownerOf(10), address(receiver));
        assertEq(receiver.calls(), 1);
        assertEq(receiver.token(), address(token));
        assertEq(receiver.operator(), address(tVault));
        assertEq(receiver.from(), address(0));
        assertEq(receiver.tokenId(), 10);
        assertEq(receiver.data(), bytes(""));

        // A contract that refuses the token does not get it: the message stays retriable.
        ERC721ReceiverRefusingTokens refusing = new ERC721ReceiverRefusingTokens();
        IBridge.Message memory message =
            _sendToTaiko(eNftA, Emma, address(refusing), _toArray(11));
        vm.chainId(taikoChainId);
        vm.prank(address(refusing));
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);
        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(11);
    }

    function test_burn_VaultBurnsForwardedTokenWhenItIsBridgedOut() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));
        BaseNFTVault.BridgeTransferOp memory op =
            _op(ethereumChainId, David, address(token), _toArray(2));
        vm.prank(Alice);
        token.approve(address(tVault), 2);

        // The vault first asks the token over ERC-165, with a capped amount of gas, whether it is
        // an ERC721. Then it pulls the token and burns it.
        vm.expectEmit(address(token));
        emit IERC721.Transfer(Alice, address(tVault), 2);
        vm.expectEmit(address(token));
        emit IERC721.Transfer(address(tVault), address(0), 2);
        vm.prank(Alice);
        IBridge.Message memory message = tVault.sendToken(op);

        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(2);
        assertEq(token.balanceOf(Alice), 1);
        assertEq(token.balanceOf(address(tVault)), 0);

        // The canonical token is released on Ethereum.
        _deliver(message);
        assertEq(eNftA.ownerOf(2), David);
    }

    function test_mint_VaultMintsForwardedTokenBackWhenMessageIsRecalled() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        IBridge.Message memory sent = _sendToEthereum(address(token), Alice, Alice, 2);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(token.balanceOf(Alice), 1);

        // The delivery fails for good on Ethereum, so nothing is released there...
        _failDelivery(sent, eVault);
        assertEq(eNftA.ownerOf(2), address(eVault));

        // ...and the recall mints the burned token back to its sender.
        vm.expectEmit(address(token));
        emit IERC721.Transfer(address(0), Alice, 2);
        vm.expectEmit(address(tVault));
        emit BaseNFTVault.TokenReleased(
            msgHash, Alice, address(eNftA), address(token), _toArray(2), new uint256[](1)
        );
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(token.ownerOf(2), Alice);
        assertEq(token.balanceOf(Alice), 2);
        // The other token ids kept their approvals.
        assertEq(token.getApproved(1), Carol);
        assertEq(token.getApproved(2), address(0));
    }

    // ---------------------------------------------------------------
    // transferFrom, approve, setApprovalForAll
    // ---------------------------------------------------------------

    function test_transferFrom_MovesForwardedToken() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        // By its holder.
        vm.expectEmit(address(token));
        emit IERC721.Transfer(Alice, David, 2);
        vm.prank(Alice);
        token.transferFrom(Alice, David, 2);
        assertEq(token.ownerOf(2), David);

        // By the account approved for the token id. The approval ends with the transfer.
        vm.expectEmit(address(token));
        emit IERC721.Transfer(Alice, Carol, 1);
        vm.prank(Carol);
        token.transferFrom(Alice, Carol, 1);
        assertEq(token.ownerOf(1), Carol);
        assertEq(token.getApproved(1), address(0));

        // By an operator of its holder.
        vm.prank(Carol);
        token.transferFrom(Bob, David, 3);
        assertEq(token.ownerOf(3), David);

        assertEq(token.balanceOf(Alice), 0);
        assertEq(token.balanceOf(Bob), 0);
        assertEq(token.balanceOf(Carol), 1);
        assertEq(token.balanceOf(David), 2);
    }

    function test_transferFrom_RevertWhen_ForwardedTokenRefusesIt() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        // The revert strings of OpenZeppelin's ERC721. Neither the owner of the token contract
        // nor the vault has a say over what a holder holds.
        address[3] memory strangers = [Bob, deployer, address(tVault)];
        for (uint256 i; i < strangers.length; ++i) {
            vm.prank(strangers[i]);
            vm.expectRevert("ERC721: caller is not token owner or approved");
            token.transferFrom(Alice, strangers[i], 1);
        }
        vm.prank(Alice);
        vm.expectRevert("ERC721: invalid token ID");
        token.transferFrom(Alice, Bob, 99);
        vm.prank(Carol);
        vm.expectRevert("ERC721: transfer from incorrect owner");
        token.transferFrom(Alice, Carol, 3);
        vm.prank(Alice);
        vm.expectRevert("ERC721: transfer to the zero address");
        token.transferFrom(Alice, address(0), 1);

        // The custom error of a library the implementation uses: `address(this)` in the
        // implementation is the token.
        vm.prank(Alice);
        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_TO_ADDR.selector);
        token.transferFrom(Alice, address(token), 1);

        assertEq(token.ownerOf(1), Alice);
        assertEq(token.ownerOf(3), Bob);
        assertEq(token.getApproved(1), Carol);
    }

    function test_approve_SetsApprovalOfForwardedToken() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit IERC721.Approval(Alice, David, 2);
        vm.prank(Alice);
        token.approve(David, 2);
        assertEq(token.getApproved(2), David);

        // An operator of the holder approves as well.
        vm.expectEmit(address(token));
        emit IERC721.Approval(Bob, David, 3);
        vm.prank(Carol);
        token.approve(David, 3);
        assertEq(token.getApproved(3), David);

        vm.prank(Bob);
        vm.expectRevert("ERC721: approve caller is not token owner or approved for all");
        token.approve(Bob, 1);
        vm.prank(Alice);
        vm.expectRevert("ERC721: approval to current owner");
        token.approve(Alice, 1);
        assertEq(token.getApproved(1), Carol);
    }

    function test_setApprovalForAll_SetsOperatorOfForwardedToken() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit IERC721.ApprovalForAll(Alice, David, true);
        vm.prank(Alice);
        token.setApprovalForAll(David, true);
        assertTrue(token.isApprovedForAll(Alice, David));
        assertFalse(token.isApprovedForAll(David, Alice));
        assertFalse(token.isApprovedForAll(Bob, David));
        vm.prank(David);
        token.transferFrom(Alice, David, 2);
        assertEq(token.ownerOf(2), David);

        vm.expectEmit(address(token));
        emit IERC721.ApprovalForAll(Alice, David, false);
        vm.prank(Alice);
        token.setApprovalForAll(David, false);
        assertFalse(token.isApprovedForAll(Alice, David));
        vm.prank(David);
        vm.expectRevert("ERC721: caller is not token owner or approved");
        token.transferFrom(Alice, David, 1);

        vm.prank(Alice);
        vm.expectRevert("ERC721: approve to caller");
        token.setApprovalForAll(Alice, true);
    }

    // ---------------------------------------------------------------
    // safeTransferFrom
    // ---------------------------------------------------------------

    function test_safeTransferFrom_CallsReceiverFromForwardedToken() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));
        ERC721ReceiverRecordingCalls receiver = new ERC721ReceiverRecordingCalls();

        vm.expectEmit(address(token));
        emit IERC721.Transfer(Alice, address(receiver), 2);
        vm.prank(Alice);
        token.safeTransferFrom(Alice, address(receiver), 2, "hello");

        // The receiver is called by the token: neither by the forwarder nor by the
        // implementation.
        assertEq(token.ownerOf(2), address(receiver));
        assertEq(receiver.calls(), 1);
        assertEq(receiver.token(), address(token));
        assertEq(receiver.operator(), Alice);
        assertEq(receiver.from(), Alice);
        assertEq(receiver.tokenId(), 2);
        assertEq(receiver.data(), bytes("hello"));

        // Without data, by the account approved for the token id.
        vm.prank(Carol);
        token.safeTransferFrom(Alice, address(receiver), 1);
        assertEq(token.ownerOf(1), address(receiver));
        assertEq(receiver.calls(), 2);
        assertEq(receiver.operator(), Carol);
        assertEq(receiver.from(), Alice);
        assertEq(receiver.tokenId(), 1);
        assertEq(receiver.data(), bytes(""));

        // An account without code is not asked.
        vm.prank(Bob);
        token.safeTransferFrom(Bob, David, 3);
        assertEq(token.ownerOf(3), David);
    }

    function test_safeTransferFrom_RevertWhen_ReceiverRefusesForwardedToken() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));
        ERC721ReceiverRefusingTokens refusing = new ERC721ReceiverRefusingTokens();

        // The error of the receiver reaches the caller through the implementation, the forwarder
        // and the token.
        vm.prank(Alice);
        vm.expectRevert(
            abi.encodeWithSelector(ERC721ReceiverRefusingTokens.TOKEN_REFUSED.selector, 2)
        );
        token.safeTransferFrom(Alice, address(refusing), 2);

        // A contract that knows nothing about receiving ERC721 tokens.
        vm.prank(Alice);
        vm.expectRevert("ERC721: transfer to non ERC721Receiver implementer");
        token.safeTransferFrom(Alice, address(eNftB), 2);

        // The forwarder is no receiver: called directly, it refuses whatever it is asked.
        vm.prank(Alice);
        vm.expectRevert(BridgedTokenForwarder.BTF_NOT_DELEGATED.selector);
        token.safeTransferFrom(Alice, address(forwarder), 2);

        assertEq(token.ownerOf(2), Alice);
        assertEq(token.balanceOf(Alice), 2);
    }

    // ---------------------------------------------------------------
    // pause, unpause
    // ---------------------------------------------------------------

    function test_pause_StopsForwardedTokenUntilItsOwnerUnpauses() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit EssentialContract.Paused(deployer);
        vm.prank(deployer);
        token.pause();
        assertTrue(token.paused());

        // Nothing moves, whoever asks.
        vm.prank(Alice);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.transferFrom(Alice, Bob, 2);
        vm.prank(Carol);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.safeTransferFrom(Alice, Carol, 1);
        vm.prank(address(tVault));
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.mint(Alice, 50);

        // The vault cannot mint the token for a message, which stays retriable...
        IBridge.Message memory message = _sendToTaiko(eNftA, Emma, Emma, _toArray(10));
        vm.chainId(taikoChainId);
        vm.prank(Emma);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertEq(token.balanceOf(Emma), 0);

        // ...nor burn it.
        BaseNFTVault.BridgeTransferOp memory op =
            _op(ethereumChainId, Alice, address(token), _toArray(2));
        vm.startPrank(Alice);
        token.approve(address(tVault), 2);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        tVault.sendToken(op);
        vm.stopPrank();
        assertEq(token.ownerOf(2), Alice);

        // Once the owner of the token unpauses it, the pending message is delivered.
        vm.expectEmit(address(token));
        emit EssentialContract.Unpaused(deployer);
        vm.prank(deployer);
        token.unpause();
        assertFalse(token.paused());
        vm.prank(Emma);
        tBridge.retryMessage(message, false);
        assertEq(token.ownerOf(10), Emma);
    }

    // ---------------------------------------------------------------
    // mint, burn
    // ---------------------------------------------------------------

    function test_mint_RevertWhen_CallerIsNotVaultOfForwardedToken() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));

        // The owner of the token, a holder, the bridge and the forwarder.
        address[4] memory callers = [deployer, Alice, address(tBridge), address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            token.mint(callers[i], 50);
            vm.prank(callers[i]);
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            token.burn(1);
        }
        assertEq(token.ownerOf(1), Alice);

        // The vault the implementation is bound to mints, and burns what it holds itself.
        vm.prank(address(tVault));
        token.mint(Emma, 50);
        assertEq(token.ownerOf(50), Emma);
        vm.prank(address(tVault));
        vm.expectRevert(BridgedERC721.BTOKEN_INVALID_BURN.selector);
        token.burn(50);
        vm.prank(address(tVault));
        vm.expectRevert("ERC721: token already minted");
        token.mint(Emma, 1);
    }

    // ---------------------------------------------------------------
    // Metadata and init
    // ---------------------------------------------------------------

    function test_tokenURI_ForwardedTokenNamesItsCanonicalToken() public {
        BridgedERC721 a = BridgedERC721(_deployForwardedToken(0));
        BridgedERC721 b = BridgedERC721(_deployForwardedToken(1));

        // Two tokens share one forwarder and one implementation, and nothing else.
        assertEq(a.name(), "Collection A");
        assertEq(a.symbol(), "NFTA");
        assertEq(a.tokenURI(1), LibBridgedToken.buildURI(address(eNftA), ethereumChainId, "1"));
        assertEq(b.name(), "Collection B");
        assertEq(b.symbol(), "NFTB");
        assertEq(b.tokenURI(1), LibBridgedToken.buildURI(address(eNftB), ethereumChainId, "1"));
        (address srcToken, uint256 srcChainId) = b.canonical();
        assertEq(srcToken, address(eNftB));
        assertEq(srcChainId, ethereumChainId);
        assertEq(b.erc721Vault(), address(tVault));

        vm.prank(Alice);
        a.transferFrom(Alice, David, 2);
        assertEq(a.ownerOf(2), David);
        assertEq(b.ownerOf(2), Alice);
    }

    function test_init_RevertWhen_ForwardedTokenIsInitializedAgain() public {
        BridgedERC721 token = BridgedERC721(_deployForwardedToken(0));
        bytes memory state = _state(address(token));

        // A stranger, the owner of the token and the vault.
        address[3] memory callers = [Frank, deployer, address(tVault)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(ALREADY_INITIALIZED));
            token.init(callers[i], address(eNftB), ethereumChainId, "EVIL", "Evil");
        }

        assertEq(_state(address(token)), state);
        assertEq(token.owner(), deployer);
    }
}
