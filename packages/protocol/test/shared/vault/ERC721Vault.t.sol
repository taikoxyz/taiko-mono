// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedTokenBeacon.h.sol";

contract TestERC721Vault is BridgedERC721BeaconTestBase {
    uint64 private constant FEE = 2_000_000;
    uint32 private constant GAS_LIMIT = 2_000_000;

    function test_721Vault_sendToken_with_invalid_token_address() public {
        vm.prank(Alice);
        vm.expectRevert(BaseNFTVault.VAULT_INVALID_TOKEN.selector);
        eVault.sendToken(_op(taikoChainId, Alice, address(0), _toArray(1)));
    }

    function test_721Vault_sendToken_with_1_tokens_but_erc721_amount_1_invalid() public {
        BaseNFTVault.BridgeTransferOp memory op =
            _op(taikoChainId, Alice, address(eNftA), _toArray(1));
        op.amounts[0] = 1;

        vm.prank(Alice);
        vm.expectRevert(BaseNFTVault.VAULT_INVALID_AMOUNT.selector);
        eVault.sendToken(op);
    }

    function test_721Vault_receive_erc721_with_ether_to_dave() public {
        uint256 etherValue = 0.1 ether;
        vm.deal(Alice, etherValue);
        vm.deal(address(tBridge), etherValue);
        eNftA.mint(Alice, 1);
        eNftA.mint(Alice, 2);

        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        BaseNFTVault.BridgeTransferOp memory op = _op(taikoChainId, David, address(eNftA), tokenIds);
        op.destOwner = address(0);
        op.fee = FEE;
        op.gasLimit = GAS_LIMIT;

        vm.startPrank(Alice);
        eNftA.setApprovalForAll(address(eVault), true);
        IBridge.Message memory message = eVault.sendToken{ value: etherValue }(op);
        vm.stopPrank();
        assertEq(message.destOwner, Alice);
        assertEq(eNftA.balanceOf(address(eVault)), 2);

        _deliver(message);

        address btoken = tVault.canonicalToBridged(ethereumChainId, address(eNftA));
        assertEq(ERC721(btoken).ownerOf(1), David);
        assertEq(ERC721(btoken).ownerOf(2), David);
        assertEq(David.balance, etherValue - FEE);
    }

    function test_721Vault_onMessageRecalled_721() public {
        vm.deal(Alice, FEE);
        vm.deal(address(tBridge), FEE);
        eNftA.mint(Alice, 1);

        BaseNFTVault.BridgeTransferOp memory op =
            _op(taikoChainId, Alice, address(eNftA), _toArray(1));
        op.fee = FEE;
        op.gasLimit = GAS_LIMIT;

        vm.startPrank(Alice);
        eNftA.approve(address(eVault), 1);
        IBridge.Message memory message = eVault.sendToken{ value: FEE }(op);
        vm.stopPrank();
        assertEq(eNftA.ownerOf(1), address(eVault));

        _failDelivery(message, tVault);
        uint256 aliceBalance = Alice.balance;
        eBridge.recallMessage(message, "");

        assertEq(eNftA.ownerOf(1), Alice);
        // The fee was for the delivery attempt, so the recall does not return it.
        assertEq(Alice.balance, aliceBalance);
    }

    function test_721Vault_bridge_back_but_owner_is_different_now_721() public {
        ERC721 btoken = ERC721(_bridgeIn(eNftA, Alice, Alice, 1));

        vm.prank(Alice);
        btoken.transferFrom(Alice, Bob, 1);

        _deliver(_sendToEthereum(address(btoken), Bob, Bob, 1));
        assertEq(eNftA.ownerOf(1), Bob);
    }

    function test_721Vault_bridge_back_but_original_owner_cannot_claim_it_anymore_if_sold_721()
        public
    {
        ERC721 btoken = ERC721(_bridgeIn(eNftA, Alice, Alice, 1));

        vm.prank(Alice);
        btoken.transferFrom(Alice, Bob, 1);
        vm.prank(Bob);
        btoken.approve(address(tVault), 1);

        vm.prank(Alice);
        vm.expectRevert("ERC721: transfer from incorrect owner");
        tVault.sendToken(_op(ethereumChainId, Alice, address(btoken), _toArray(1)));
    }

    function test_721Vault_shall_not_be_able_to_burn_arbitrarily() public {
        BridgedERC721 btoken = BridgedERC721(_bridgeIn(eNftA, Alice, Alice, 1));
        BaseNFTVault.BridgeTransferOp memory op =
            _op(ethereumChainId, Alice, address(btoken), _toArray(1));
        op.fee = FEE;
        op.gasLimit = GAS_LIMIT;
        vm.deal(Alice, FEE);

        // Alice hasn't approved the vault yet!
        vm.prank(Alice);
        vm.expectRevert("ERC721: caller is not token owner or approved");
        tVault.sendToken{ value: FEE }(op);

        // Also Vault cannot burn tokens it does not own (even if the priv key compromised)
        vm.prank(address(tVault));
        vm.expectRevert(BridgedERC721.BTOKEN_INVALID_BURN.selector);
        btoken.burn(1);

        // After approve() ERC721Vault can transfer and burn
        vm.startPrank(Alice);
        btoken.approve(address(tVault), 1);
        tVault.sendToken{ value: FEE }(op);
        vm.stopPrank();
        vm.expectRevert("ERC721: invalid token ID");
        btoken.ownerOf(1);
    }
}
