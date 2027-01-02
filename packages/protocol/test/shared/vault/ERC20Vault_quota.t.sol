// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../helpers/CountingQuotaManager.sol";
import "./ERC20Vault.h.sol";

/// @dev Verifies that the ERC20Vault debits the token quota exactly for the tokens actually
/// delivered to a recipient ("debit only on actual release"). Because the vault consumes quota in
/// the same atomic call that transfers/mints the tokens, a reverted (e.g. out-of-quota) delivery
/// releases nothing and debits nothing, and each successful delivery is debited exactly once.
/// @dev Both release paths are covered: delivering a message from another chain debits the quota,
/// while refunding a recalled message does not. A recall only returns what its message pulled or
/// burned in `sendToken`, so it is never a net outflow, and debiting it would let anyone exhaust a
/// token's quota at zero net cost with a send-fail-recall cycle.
contract TestERC20Vault_quota is ERC20VaultTestBase {
    CountingQuotaManager private qm;

    function setUpOnEthereum() internal override {
        qm = new CountingQuotaManager();
        // The bridged refund branch deploys a bridged token, which runs the implementation the
        // vault is built with.
        eVault = deployERC20Vault(address(qm), type(BridgedERC20V2).creationCode);

        eERC20Token1 = new FreeMintERC20Token("ERC20", "ERC20");
        eERC20Token1.mint(address(eVault));
    }

    // A successful delivery debits the quota exactly by the released amount.
    function test_quota_receive_success_debits_amount() public {
        vm.chainId(taikoChainId);

        uint64 amount = 10;
        uint256 bobBefore = eERC20Token1.balanceOf(Bob);

        _receive(_canonical(), amount);

        assertEq(eERC20Token1.balanceOf(Bob) - bobBefore, amount);
        assertEq(qm.consumed(address(eERC20Token1)), amount);
        assertEq(qm.totalConsumed(), amount);
    }

    // When quota is insufficient the delivery reverts and releases nothing.
    function test_quota_receive_insufficient_reverts_and_releases_nothing() public {
        vm.chainId(taikoChainId);

        uint64 amount = 10;
        qm.setLimit(amount - 1);

        uint256 bobBefore = eERC20Token1.balanceOf(Bob);
        uint256 vaultBefore = eERC20Token1.balanceOf(address(eVault));

        // Pre-build args so `expectRevert` targets the bridge call, not the token metadata reads.
        ERC20Vault.CanonicalERC20 memory canonical = _canonical();
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        _receive(canonical, amount);

        assertEq(eERC20Token1.balanceOf(Bob), bobBefore);
        assertEq(eERC20Token1.balanceOf(address(eVault)), vaultBefore);
        assertEq(qm.totalConsumed(), 0);
    }

    // A refund is exempt from the quota: it only returns what its message pulled in sendToken, so
    // nothing is debited and the quota manager is not even called.
    function test_quota_recall_refund_debits_nothing() public {
        vm.chainId(taikoChainId);

        uint64 amount = 10;
        uint256 aliceBefore = eERC20Token1.balanceOf(Alice);

        // Pre-build the message: it reads token metadata, which would consume the prank.
        IBridge.Message memory message = _recallMessage(_canonical(), amount);
        vm.prank(address(tBridge));
        eVault.onMessageRecalled(message, bytes32(0));

        assertEq(eERC20Token1.balanceOf(Alice) - aliceBefore, amount);
        assertEq(qm.calls(), 0);
        assertEq(qm.totalConsumed(), 0);
    }

    // The mint branch of `_transferTokens` is exempt as well: a refund whose canonical lives on a
    // third chain re-mints exactly what the send burned, and debits nothing even when a delivery of
    // that size would be out of quota.
    function test_quota_recall_refund_of_a_bridged_token_debits_nothing() public {
        vm.chainId(taikoChainId);

        uint64 amount = 10;
        qm.setLimit(amount - 1);

        // chainId 999 != block.chainid, so the refund takes the mint branch.
        ERC20Vault.CanonicalERC20 memory foreign = _canonical(eERC20Token1, 999);

        IBridge.Message memory message = _recallMessage(foreign, amount);
        vm.prank(address(tBridge));
        eVault.onMessageRecalled(message, bytes32(0));

        address btoken = eVault.canonicalToBridged(999, address(eERC20Token1));
        assertTrue(btoken != address(0), "bridged token not deployed");
        assertEq(BridgedERC20(btoken).balanceOf(Alice), amount);
        assertEq(qm.consumed(btoken), 0);
        assertEq(qm.calls(), 0);
    }

    // Releasing zero tokens skips the quota manager call entirely.
    function test_quota_zero_amount_skips_external_call() public {
        vm.chainId(taikoChainId);

        _receive(_canonical(), 0);

        assertEq(qm.calls(), 0);
        assertEq(qm.totalConsumed(), 0);
    }
}
