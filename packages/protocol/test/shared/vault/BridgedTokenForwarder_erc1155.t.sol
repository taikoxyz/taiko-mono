// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BaseNFTVault,
    BridgedERC1155,
    EssentialContract,
    IBridge,
    IERC1155
} from "./BridgedTokenBeacon.h.sol";
import { ForwarderERC1155Kit } from "./BridgedTokenForwarder.h.sol";
import { IERC1155Receiver } from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { LibBridgedToken } from "src/shared/vault/LibBridgedToken.sol";

/// @dev A contract that accepts ERC1155 tokens and keeps what it was told about the last ones.
contract ERC1155ReceiverRecordingCalls is IERC1155Receiver {
    uint256 public singleCalls;
    uint256 public batchCalls;
    address public token;
    address public operator;
    address public from;
    bytes public data;
    uint256[] private _lastIds;
    uint256[] private _lastValues;

    function onERC1155Received(
        address _operator,
        address _from,
        uint256 _id,
        uint256 _value,
        bytes calldata _data
    )
        external
        returns (bytes4)
    {
        ++singleCalls;
        token = msg.sender;
        operator = _operator;
        from = _from;
        data = _data;
        _lastIds = [_id];
        _lastValues = [_value];
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(
        address _operator,
        address _from,
        uint256[] calldata _ids,
        uint256[] calldata _values,
        bytes calldata _data
    )
        external
        returns (bytes4)
    {
        ++batchCalls;
        token = msg.sender;
        operator = _operator;
        from = _from;
        data = _data;
        _lastIds = _ids;
        _lastValues = _values;
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }

    function lastIds() external view returns (uint256[] memory) {
        return _lastIds;
    }

    function lastValues() external view returns (uint256[] memory) {
        return _lastValues;
    }

    function supportsInterface(bytes4 _interfaceId) external pure returns (bool) {
        return _interfaceId == type(IERC1155Receiver).interfaceId
            || _interfaceId == type(IERC165).interfaceId;
    }
}

/// @dev A contract that refuses ERC1155 tokens: a single one by not returning what the standard
/// asks for, a batch with a reason.
contract ERC1155ReceiverRefusingTokens is IERC1155Receiver {
    function onERC1155Received(
        address,
        address,
        uint256,
        uint256,
        bytes calldata
    )
        external
        pure
        returns (bytes4)
    {
        return bytes4(0);
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    )
        external
        pure
        returns (bytes4)
    {
        revert("no batches here");
    }

    function supportsInterface(bytes4 _interfaceId) external pure returns (bool) {
        return _interfaceId == type(IERC1155Receiver).interfaceId
            || _interfaceId == type(IERC165).interfaceId;
    }
}

/// @dev A legacy ERC1155 that moved to the forwarder, used the way a bridged ERC1155 is used:
/// bridged in and out through the real vaults and bridges, transferred one id or several at a
/// time, handed to contracts, paused. The token runs the `BridgedERC1155` the vault names,
/// through the forwarder.
/// @dev Every test starts from the token `_deployForwardedToken(0)` returns: the bridged token of
/// collection A, owned by the vault owner. Alice holds 70 of the token id 1 and 50 of the token id
/// 2, Bob holds 30 of the token id 1. Carol is an operator of Alice.
contract TestBridgedTokenForwarder_erc1155 is ForwarderERC1155Kit {
    // ---------------------------------------------------------------
    // Bridging in and out through the vault
    // ---------------------------------------------------------------

    function test_mintBatch_VaultMintsForwardedTokenWhenMessageIsDelivered() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        uint256 vaultNonce = vm.getNonce(address(tVault));
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(5, 10, 6, 20);

        IBridge.Message memory message = _sendToTaiko(eNftA, Emma, Emma, tokenIds, amounts);
        bytes32 msgHash = eBridge.hashMessage(message);

        // The vault mints the token it has for the collection, all ids at once; the event comes
        // from the token, not from the forwarder or the implementation.
        vm.expectEmit(address(token));
        emit IERC1155.TransferBatch(address(tVault), address(0), Emma, tokenIds, amounts);
        vm.expectEmit(address(tVault));
        emit BaseNFTVault.TokenReceived(
            msgHash,
            Emma,
            Emma,
            ethereumChainId,
            address(eNftA),
            address(token),
            tokenIds,
            amounts
        );
        _deliver(message);

        // It deployed nothing.
        assertEq(vm.getNonce(address(tVault)), vaultNonce, "the vault deployed a token");
        assertEq(tVault.canonicalToBridged(ethereumChainId, address(eNftA)), address(token));
        assertEq(token.balanceOf(Emma, 5), 10);
        assertEq(token.balanceOf(Emma, 6), 20);
        assertEq(eNftA.balanceOf(address(eVault), 6), 20);
        _assertIsForwardedBy(address(token), forwarder);
    }

    function test_mintBatch_VaultMintsForwardedTokenToContractThatAcceptsIt() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        ERC1155ReceiverRecordingCalls receiver = new ERC1155ReceiverRecordingCalls();
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(5, 10, 6, 20);

        _deliver(_sendToTaiko(eNftA, Emma, address(receiver), tokenIds, amounts));

        // The receiver is called by the token and told that the vault minted a batch.
        assertEq(token.balanceOf(address(receiver), 5), 10);
        assertEq(token.balanceOf(address(receiver), 6), 20);
        assertEq(receiver.batchCalls(), 1);
        assertEq(receiver.singleCalls(), 0);
        assertEq(receiver.token(), address(token));
        assertEq(receiver.operator(), address(tVault));
        assertEq(receiver.from(), address(0));
        assertEq(receiver.lastIds(), tokenIds);
        assertEq(receiver.lastValues(), amounts);
        assertEq(receiver.data(), bytes(""));

        // A contract that refuses the batch does not get it: the message stays retriable.
        ERC1155ReceiverRefusingTokens refusing = new ERC1155ReceiverRefusingTokens();
        IBridge.Message memory message =
            _sendToTaiko(eNftA, Emma, address(refusing), tokenIds, amounts);
        vm.chainId(taikoChainId);
        vm.prank(address(refusing));
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertEq(token.balanceOf(address(refusing), 5), 0);
    }

    function test_burn_VaultBurnsForwardedTokenWhenItIsBridgedOut() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 10, 2, 5);
        BaseNFTVault.BridgeTransferOp memory op =
            _op(ethereumChainId, David, address(token), tokenIds, amounts);
        vm.prank(Alice);
        token.setApprovalForAll(address(tVault), true);

        // The vault first asks the token over ERC-165, with a capped amount of gas, whether it is
        // an ERC1155. Then it pulls the batch and burns it id by id.
        vm.expectEmit(address(token));
        emit IERC1155.TransferBatch(address(tVault), Alice, address(tVault), tokenIds, amounts);
        vm.expectEmit(address(token));
        emit IERC1155.TransferSingle(address(tVault), address(tVault), address(0), 1, 10);
        vm.expectEmit(address(token));
        emit IERC1155.TransferSingle(address(tVault), address(tVault), address(0), 2, 5);
        vm.prank(Alice);
        IBridge.Message memory message = tVault.sendToken(op);

        assertEq(token.balanceOf(Alice, 1), 60);
        assertEq(token.balanceOf(Alice, 2), 45);
        assertEq(token.balanceOf(address(tVault), 1), 0);
        assertEq(token.balanceOf(address(tVault), 2), 0);

        // The canonical tokens are released on Ethereum.
        _deliver(message);
        assertEq(eNftA.balanceOf(David, 1), 10);
        assertEq(eNftA.balanceOf(David, 2), 5);
    }

    function test_mintBatch_VaultMintsForwardedTokenBackWhenMessageIsRecalled() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));

        IBridge.Message memory sent = _sendToEthereum(address(token), Alice, Alice, 1, 10);
        bytes32 msgHash = tBridge.hashMessage(sent);
        assertEq(token.balanceOf(Alice, 1), 60);

        // The delivery fails for good on Ethereum, so nothing is released there...
        _failDelivery(sent, eVault);
        assertEq(eNftA.balanceOf(Alice, 1), 0);

        // ...and the recall mints the burned tokens back to their sender.
        vm.expectEmit(address(token));
        emit IERC1155.TransferBatch(address(tVault), address(0), Alice, _toArray(1), _toArray(10));
        vm.expectEmit(address(tVault));
        emit BaseNFTVault.TokenReleased(
            msgHash, Alice, address(eNftA), address(token), _toArray(1), _toArray(10)
        );
        tBridge.recallMessage(sent, "");

        assertTrue(tBridge.messageStatus(msgHash) == IBridge.Status.RECALLED);
        assertEq(token.balanceOf(Alice, 1), 70);
        assertEq(token.balanceOf(Alice, 2), 50);
    }

    // ---------------------------------------------------------------
    // safeTransferFrom, safeBatchTransferFrom, setApprovalForAll
    // ---------------------------------------------------------------

    function test_safeTransferFrom_MovesBalanceOfForwardedToken() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));

        // By the holder.
        vm.expectEmit(address(token));
        emit IERC1155.TransferSingle(Alice, Alice, David, 2, 7);
        vm.prank(Alice);
        token.safeTransferFrom(Alice, David, 2, 7, "");
        assertEq(token.balanceOf(Alice, 2), 43);
        assertEq(token.balanceOf(David, 2), 7);

        // By an operator of the holder.
        vm.expectEmit(address(token));
        emit IERC1155.TransferSingle(Carol, Alice, David, 1, 5);
        vm.prank(Carol);
        token.safeTransferFrom(Alice, David, 1, 5, "");
        assertEq(token.balanceOf(Alice, 1), 65);
        assertEq(token.balanceOf(David, 1), 5);

        // The whole balance, and nothing.
        vm.prank(Bob);
        token.safeTransferFrom(Bob, David, 1, 30, "");
        vm.prank(Bob);
        token.safeTransferFrom(Bob, David, 1, 0, "");
        assertEq(token.balanceOf(Bob, 1), 0);
        assertEq(token.balanceOf(David, 1), 35);
    }

    function test_safeBatchTransferFrom_MovesBalancesOfForwardedToken() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 3, 2, 4);

        vm.expectEmit(address(token));
        emit IERC1155.TransferBatch(Alice, Alice, David, tokenIds, amounts);
        vm.prank(Alice);
        token.safeBatchTransferFrom(Alice, David, tokenIds, amounts, "");

        // By an operator of the holder.
        vm.expectEmit(address(token));
        emit IERC1155.TransferBatch(Carol, Alice, Bob, tokenIds, amounts);
        vm.prank(Carol);
        token.safeBatchTransferFrom(Alice, Bob, tokenIds, amounts, "");

        address[] memory accounts = new address[](6);
        uint256[] memory ids = new uint256[](6);
        (accounts[0], accounts[1], accounts[2]) = (Alice, Bob, David);
        (accounts[3], accounts[4], accounts[5]) = (Alice, Bob, David);
        (ids[0], ids[1], ids[2], ids[3], ids[4], ids[5]) = (1, 1, 1, 2, 2, 2);
        uint256[] memory balances = token.balanceOfBatch(accounts, ids);
        assertEq(balances[0], 64);
        assertEq(balances[1], 33);
        assertEq(balances[2], 3);
        assertEq(balances[3], 42);
        assertEq(balances[4], 4);
        assertEq(balances[5], 4);
    }

    function test_safeTransferFrom_RevertWhen_ForwardedTokenRefusesIt() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 3, 2, 4);

        // The revert strings of OpenZeppelin's ERC1155. Neither the owner of the token contract
        // nor the vault has a say over what a holder holds.
        address[3] memory strangers = [Bob, deployer, address(tVault)];
        for (uint256 i; i < strangers.length; ++i) {
            vm.prank(strangers[i]);
            vm.expectRevert("ERC1155: caller is not token owner or approved");
            token.safeTransferFrom(Alice, Bob, 1, 1, "");
            vm.prank(strangers[i]);
            vm.expectRevert("ERC1155: caller is not token owner or approved");
            token.safeBatchTransferFrom(Alice, Bob, tokenIds, amounts, "");
        }
        vm.prank(Bob);
        vm.expectRevert("ERC1155: insufficient balance for transfer");
        token.safeTransferFrom(Bob, Alice, 1, 31, "");
        vm.prank(Bob);
        vm.expectRevert("ERC1155: insufficient balance for transfer");
        token.safeBatchTransferFrom(Bob, Alice, tokenIds, amounts, "");
        vm.prank(Alice);
        vm.expectRevert("ERC1155: transfer to the zero address");
        token.safeTransferFrom(Alice, address(0), 1, 1, "");
        vm.prank(Alice);
        vm.expectRevert("ERC1155: ids and amounts length mismatch");
        token.safeBatchTransferFrom(Alice, Bob, tokenIds, _toArray(1), "");

        // The custom error of a library the implementation uses: `address(this)` in the
        // implementation is the token.
        vm.prank(Alice);
        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_TO_ADDR.selector);
        token.safeTransferFrom(Alice, address(token), 1, 1, "");
        vm.prank(Alice);
        vm.expectRevert(LibBridgedToken.BTOKEN_INVALID_TO_ADDR.selector);
        token.safeBatchTransferFrom(Alice, address(token), tokenIds, amounts, "");

        assertEq(token.balanceOf(Alice, 1), 70);
        assertEq(token.balanceOf(Alice, 2), 50);
        assertEq(token.balanceOf(Bob, 1), 30);
    }

    function test_setApprovalForAll_SetsOperatorOfForwardedToken() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));

        vm.expectEmit(address(token));
        emit IERC1155.ApprovalForAll(Bob, David, true);
        vm.prank(Bob);
        token.setApprovalForAll(David, true);
        assertTrue(token.isApprovedForAll(Bob, David));
        assertFalse(token.isApprovedForAll(David, Bob));
        assertFalse(token.isApprovedForAll(Alice, David));
        vm.prank(David);
        token.safeTransferFrom(Bob, David, 1, 10, "");
        assertEq(token.balanceOf(David, 1), 10);

        vm.expectEmit(address(token));
        emit IERC1155.ApprovalForAll(Bob, David, false);
        vm.prank(Bob);
        token.setApprovalForAll(David, false);
        vm.prank(David);
        vm.expectRevert("ERC1155: caller is not token owner or approved");
        token.safeTransferFrom(Bob, David, 1, 10, "");

        vm.prank(Bob);
        vm.expectRevert("ERC1155: setting approval status for self");
        token.setApprovalForAll(Bob, true);
    }

    // ---------------------------------------------------------------
    // Receivers
    // ---------------------------------------------------------------

    function test_safeTransferFrom_CallsReceiverFromForwardedToken() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        ERC1155ReceiverRecordingCalls receiver = new ERC1155ReceiverRecordingCalls();

        vm.prank(Alice);
        token.safeTransferFrom(Alice, address(receiver), 2, 7, "hello");

        // The receiver is called by the token: neither by the forwarder nor by the
        // implementation.
        assertEq(token.balanceOf(address(receiver), 2), 7);
        assertEq(receiver.singleCalls(), 1);
        assertEq(receiver.batchCalls(), 0);
        assertEq(receiver.token(), address(token));
        assertEq(receiver.operator(), Alice);
        assertEq(receiver.from(), Alice);
        assertEq(receiver.lastIds(), _toArray(2));
        assertEq(receiver.lastValues(), _toArray(7));
        assertEq(receiver.data(), bytes("hello"));

        // A batch, by an operator of the holder.
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 3, 2, 4);
        vm.prank(Carol);
        token.safeBatchTransferFrom(Alice, address(receiver), tokenIds, amounts, "batch");
        assertEq(token.balanceOf(address(receiver), 1), 3);
        assertEq(token.balanceOf(address(receiver), 2), 11);
        assertEq(receiver.singleCalls(), 1);
        assertEq(receiver.batchCalls(), 1);
        assertEq(receiver.operator(), Carol);
        assertEq(receiver.from(), Alice);
        assertEq(receiver.lastIds(), tokenIds);
        assertEq(receiver.lastValues(), amounts);
        assertEq(receiver.data(), bytes("batch"));
    }

    function test_safeTransferFrom_RevertWhen_ReceiverRefusesForwardedToken() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        ERC1155ReceiverRefusingTokens refusing = new ERC1155ReceiverRefusingTokens();
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 3, 2, 4);

        vm.prank(Alice);
        vm.expectRevert("ERC1155: ERC1155Receiver rejected tokens");
        token.safeTransferFrom(Alice, address(refusing), 1, 1, "");

        // The reason of the receiver reaches the caller through the implementation, the forwarder
        // and the token.
        vm.prank(Alice);
        vm.expectRevert("no batches here");
        token.safeBatchTransferFrom(Alice, address(refusing), tokenIds, amounts, "");

        // A contract that knows nothing about receiving ERC1155 tokens, and the forwarder, which
        // refuses whatever it is asked directly.
        address[2] memory notReceivers = [address(eNftB), address(forwarder)];
        for (uint256 i; i < notReceivers.length; ++i) {
            vm.prank(Alice);
            vm.expectRevert("ERC1155: transfer to non-ERC1155Receiver implementer");
            token.safeTransferFrom(Alice, notReceivers[i], 1, 1, "");
            vm.prank(Alice);
            vm.expectRevert("ERC1155: transfer to non-ERC1155Receiver implementer");
            token.safeBatchTransferFrom(Alice, notReceivers[i], tokenIds, amounts, "");
        }

        assertEq(token.balanceOf(Alice, 1), 70);
        assertEq(token.balanceOf(Alice, 2), 50);
        assertEq(token.balanceOf(address(forwarder), 1), 0);
    }

    // ---------------------------------------------------------------
    // pause, unpause
    // ---------------------------------------------------------------

    function test_pause_StopsForwardedTokenUntilItsOwnerUnpauses() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 3, 2, 4);

        vm.expectEmit(address(token));
        emit EssentialContract.Paused(deployer);
        vm.prank(deployer);
        token.pause();
        assertTrue(token.paused());

        // Nothing moves, whoever asks.
        vm.prank(Alice);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.safeTransferFrom(Alice, Bob, 1, 1, "");
        vm.prank(Carol);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.safeBatchTransferFrom(Alice, Bob, tokenIds, amounts, "");
        vm.prank(address(tVault));
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.mintBatch(Alice, tokenIds, amounts);

        // The vault cannot mint the token for a message, which stays retriable...
        IBridge.Message memory message = _sendToTaiko(eNftA, Emma, Emma, tokenIds, amounts);
        vm.chainId(taikoChainId);
        vm.prank(Emma);
        (IBridge.Status status,) = tBridge.processMessage(message, "");
        assertTrue(status == IBridge.Status.RETRIABLE);
        assertEq(token.balanceOf(Emma, 1), 0);

        // ...nor burn it.
        BaseNFTVault.BridgeTransferOp memory op =
            _op(ethereumChainId, Alice, address(token), tokenIds, amounts);
        vm.startPrank(Alice);
        token.setApprovalForAll(address(tVault), true);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        tVault.sendToken(op);
        vm.stopPrank();
        assertEq(token.balanceOf(Alice, 1), 70);

        // Once the owner of the token unpauses it, the pending message is delivered.
        vm.expectEmit(address(token));
        emit EssentialContract.Unpaused(deployer);
        vm.prank(deployer);
        token.unpause();
        assertFalse(token.paused());
        vm.prank(Emma);
        tBridge.retryMessage(message, false);
        assertEq(token.balanceOf(Emma, 1), 3);
        assertEq(token.balanceOf(Emma, 2), 4);
    }

    // ---------------------------------------------------------------
    // mintBatch, burn
    // ---------------------------------------------------------------

    function test_mintBatch_RevertWhen_CallerIsNotVaultOfForwardedToken() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
        (uint256[] memory tokenIds, uint256[] memory amounts) = _pair(1, 3, 2, 4);

        // The owner of the token, a holder, the bridge and the forwarder.
        address[4] memory callers = [deployer, Alice, address(tBridge), address(forwarder)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            token.mintBatch(callers[i], tokenIds, amounts);
            vm.prank(callers[i]);
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            token.burn(1, 1);
        }
        assertEq(token.balanceOf(Alice, 1), 70);

        // The vault the implementation is bound to mints, and burns what it holds itself.
        vm.prank(address(tVault));
        token.mintBatch(Emma, tokenIds, amounts);
        assertEq(token.balanceOf(Emma, 1), 3);
        assertEq(token.balanceOf(Emma, 2), 4);
        vm.prank(address(tVault));
        vm.expectRevert("ERC1155: burn amount exceeds balance");
        token.burn(1, 1);
    }

    // ---------------------------------------------------------------
    // Metadata and init
    // ---------------------------------------------------------------

    function test_uri_ForwardedTokenNamesItsCanonicalToken() public {
        BridgedERC1155 a = BridgedERC1155(_deployForwardedToken(0));
        BridgedERC1155 b = BridgedERC1155(_deployForwardedToken(1));

        // Two tokens share one forwarder and one implementation, and nothing else.
        assertEq(a.name(), "Collection A");
        assertEq(a.symbol(), "MTA");
        assertEq(a.uri(1), LibBridgedToken.buildURI(address(eNftA), ethereumChainId, ""));
        assertEq(b.name(), "Collection B");
        assertEq(b.symbol(), "MTB");
        assertEq(b.uri(1), LibBridgedToken.buildURI(address(eNftB), ethereumChainId, ""));
        (address srcToken, uint256 srcChainId) = b.canonical();
        assertEq(srcToken, address(eNftB));
        assertEq(srcChainId, ethereumChainId);
        assertEq(b.erc1155Vault(), address(tVault));

        vm.prank(Alice);
        a.safeTransferFrom(Alice, David, 2, 7, "");
        assertEq(a.balanceOf(David, 2), 7);
        assertEq(b.balanceOf(David, 2), 0);
        assertEq(b.balanceOf(Alice, 2), 50);
    }

    function test_init_RevertWhen_ForwardedTokenIsInitializedAgain() public {
        BridgedERC1155 token = BridgedERC1155(_deployForwardedToken(0));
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

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Two token ids and an amount of each.
    function _pair(
        uint256 _id0,
        uint256 _amount0,
        uint256 _id1,
        uint256 _amount1
    )
        private
        pure
        returns (uint256[] memory ids_, uint256[] memory amounts_)
    {
        ids_ = new uint256[](2);
        amounts_ = new uint256[](2);
        (ids_[0], ids_[1]) = (_id0, _id1);
        (amounts_[0], amounts_[1]) = (_amount0, _amount1);
    }
}
