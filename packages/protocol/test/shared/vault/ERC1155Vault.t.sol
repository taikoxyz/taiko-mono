// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";

contract TestERC1155Vault is BridgedERC1155BeaconTestBase {
    uint64 private constant FEE = 2_000_000;
    uint32 private constant GAS_LIMIT = 2_000_000;

    function test_1155Vault_sendToken_with_invalid_token_address_1155() public {
        vm.prank(Alice);
        vm.expectRevert(BaseNFTVault.VAULT_INVALID_TOKEN.selector);
        eVault.sendToken(_op(taikoChainId, Alice, address(0), _toArray(1), _toArray(2)));
    }

    function test_1155Vault_sendToken_with_0_tokens_1155() public {
        vm.prank(Alice);
        vm.expectRevert(BaseNFTVault.VAULT_INVALID_AMOUNT.selector);
        eVault.sendToken(_op(taikoChainId, Alice, address(eNftA), _toArray(1), _toArray(0)));
    }

    function test_1155Vault_receive_erc1155_with_ether_to_dave() public {
        uint256 etherValue = 0.1 ether;
        vm.deal(Alice, etherValue);
        vm.deal(address(tBridge), etherValue);
        // A collection without a name and a symbol, which ERC1155 does not require.
        CanonicalERC1155Token token = new CanonicalERC1155Token("", "");
        token.mint(Alice, 1, 10);
        token.mint(Alice, 2, 10);

        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 2;
        amounts[1] = 5;
        BaseNFTVault.BridgeTransferOp memory op =
            _op(taikoChainId, David, address(token), tokenIds, amounts);
        op.destOwner = address(0);
        op.fee = FEE;
        op.gasLimit = GAS_LIMIT;

        vm.startPrank(Alice);
        token.setApprovalForAll(address(eVault), true);
        IBridge.Message memory message = eVault.sendToken{ value: etherValue }(op);
        vm.stopPrank();
        assertEq(message.destOwner, Alice);
        assertEq(token.balanceOf(Alice, 1), 8);
        assertEq(token.balanceOf(address(eVault), 1), 2);
        assertEq(token.balanceOf(address(eVault), 2), 5);

        _deliver(message);

        address btoken = tVault.canonicalToBridged(ethereumChainId, address(token));
        assertEq(ERC1155(btoken).balanceOf(David, 1), 2);
        assertEq(ERC1155(btoken).balanceOf(David, 2), 5);
        assertEq(David.balance, etherValue - FEE);
    }

    function test_1155Vault_onMessageRecalled_1155() public {
        vm.deal(Alice, FEE);
        vm.deal(address(tBridge), FEE);
        eNftA.mint(Alice, 1, 2);

        BaseNFTVault.BridgeTransferOp memory op =
            _op(taikoChainId, Alice, address(eNftA), _toArray(1), _toArray(2));
        op.fee = FEE;
        op.gasLimit = GAS_LIMIT;

        vm.startPrank(Alice);
        eNftA.setApprovalForAll(address(eVault), true);
        IBridge.Message memory message = eVault.sendToken{ value: FEE }(op);
        vm.stopPrank();
        assertEq(eNftA.balanceOf(Alice, 1), 0);
        assertEq(eNftA.balanceOf(address(eVault), 1), 2);

        _failDelivery(message, tVault);
        uint256 aliceBalance = Alice.balance;
        eBridge.recallMessage(message, "");

        assertEq(eNftA.balanceOf(Alice, 1), 2);
        assertEq(eNftA.balanceOf(address(eVault), 1), 0);
        // The fee was for the delivery attempt, so the recall does not return it.
        assertEq(Alice.balance, aliceBalance);
    }

    function test_1155Vault_bridge_back_but_original_owner_cannot_claim_it_anymore_if_sold_1155()
        public
    {
        ERC1155 btoken = ERC1155(_bridgeIn(eNftA, Alice, Alice, 1, 1));

        vm.prank(Alice);
        btoken.safeTransferFrom(Alice, Bob, 1, 1, "");
        vm.prank(Bob);
        btoken.setApprovalForAll(address(tVault), true);
        // Without her own approval the send would fail even if Alice still had the token.
        vm.prank(Alice);
        btoken.setApprovalForAll(address(tVault), true);

        vm.prank(Alice);
        vm.expectRevert("ERC1155: insufficient balance for transfer");
        tVault.sendToken(_op(ethereumChainId, Alice, address(btoken), _toArray(1), _toArray(1)));
    }

    function test_1155Vault_shall_not_be_able_to_burn_arbitrarily() public {
        BridgedERC1155 btoken = BridgedERC1155(_bridgeIn(eNftA, Alice, Alice, 0, 1));
        BaseNFTVault.BridgeTransferOp memory op =
            _op(ethereumChainId, Alice, address(btoken), _toArray(0), _toArray(1));
        op.fee = FEE;
        op.gasLimit = GAS_LIMIT;
        vm.deal(Alice, FEE);

        // Alice hasn't approved the vault yet!
        vm.prank(Alice);
        vm.expectRevert("ERC1155: caller is not token owner or approved");
        tVault.sendToken{ value: FEE }(op);

        // Also Vault cannot burn tokens it does not own (even if the priv key compromised)
        vm.prank(address(tVault));
        vm.expectRevert("ERC1155: burn amount exceeds balance");
        btoken.burn(0, 20);

        // After setApprovalForAll() ERC1155Vault can transfer and burn
        vm.startPrank(Alice);
        btoken.setApprovalForAll(address(tVault), true);
        tVault.sendToken{ value: FEE }(op);
        vm.stopPrank();
        assertEq(btoken.balanceOf(Alice, 0), 0);
    }
}
