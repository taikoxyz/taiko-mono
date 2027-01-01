// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../CommonTest.sol";

contract TestQuotaManager is CommonTest {
    // Contracts on Ethereum
    QuotaManager private qm;
    address private bridge = randAddress();
    address private erc20Vault = randAddress();

    function setUpOnEthereum() internal override {
        qm = deployQuotaManager(bridge, erc20Vault);
    }

    function test_quota_manager_consume_configged() public {
        address Ether = address(0);
        assertEq(qm.availableQuota(Ether, 0), qm.UNLIMITED_QUOTA());

        vm.expectRevert();
        qm.updateQuota(Ether, 10 ether);

        vm.expectRevert();
        qm.setQuotaPeriod(24 hours);

        vm.prank(deployer);
        qm.updateQuota(Ether, 10 ether);
        assertEq(qm.availableQuota(address(0), 0), 10 ether);

        vm.expectRevert(QuotaManager.QM_PERMISSION_DENIED.selector);
        qm.consumeQuota(Ether, 5 ether);

        vm.prank(bridge);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        qm.consumeQuota(Ether, 11 ether);

        vm.prank(bridge);
        qm.consumeQuota(Ether, 6 ether);
        assertEq(qm.availableQuota(Ether, 0), 4 ether);

        assertEq(qm.availableQuota(Ether, 3 hours), 4 ether + 10 ether * 3 / 24);

        vm.warp(block.timestamp + 3 hours);
        assertEq(qm.availableQuota(Ether, 0), 4 ether + 10 ether * 3 / 24);

        vm.warp(block.timestamp + 24 hours);
        assertEq(qm.availableQuota(Ether, 0), 10 ether);

        vm.startPrank(deployer);
        vm.expectRevert(QuotaManager.QM_INVALID_PARAM.selector);
        qm.setQuotaPeriod(0);

        qm.setQuotaPeriod(12 hours);
        vm.stopPrank();

        vm.prank(bridge);
        qm.consumeQuota(Ether, 5 ether);
        assertEq(qm.availableQuota(Ether, 0), 5 ether);
        assertEq(qm.availableQuota(Ether, 6 hours), 5 ether + 10 ether * 6 / 12);
    }

    function test_quota_manager_constructor_initializes_quotas() public {
        address[] memory tokens = new address[](3);
        tokens[0] = address(0);
        tokens[1] = address(1);
        tokens[2] = address(2);

        uint104[] memory quotas = new uint104[](3);
        quotas[0] = 250 ether;
        quotas[1] = 10_000_000 ether;
        quotas[2] = 150_000_000_000;

        QuotaManager manager =
            new QuotaManager(deployer, bridge, erc20Vault, 24 hours, tokens, quotas);

        assertEq(manager.availableQuota(tokens[0], 0), quotas[0]);
        assertEq(manager.availableQuota(tokens[1], 0), quotas[1]);
        assertEq(manager.availableQuota(tokens[2], 0), quotas[2]);
        assertEq(manager.availableQuota(address(3), 0), manager.UNLIMITED_QUOTA());
    }

    function test_quota_manager_consume_unconfigged() public {
        address token = address(999);
        assertEq(qm.UNLIMITED_QUOTA(), type(uint256).max);
        assertEq(qm.availableQuota(token, 0), qm.UNLIMITED_QUOTA());

        vm.prank(bridge);
        qm.consumeQuota(token, 6 ether);
        assertEq(qm.availableQuota(token, 0), qm.UNLIMITED_QUOTA());
    }

    function test_quota_manager_consume_emits_event() public {
        address Ether = address(0);

        vm.prank(deployer);
        qm.updateQuota(Ether, 10 ether);

        vm.expectEmit();
        emit QuotaManager.QuotaConsumed(Ether, 6 ether, 4 ether);

        vm.prank(bridge);
        qm.consumeQuota(Ether, 6 ether);

        assertEq(qm.availableQuota(Ether, 0), 4 ether);
    }

    function test_quota_manager_restores_fully_after_long_period() public {
        address Ether = address(0);

        vm.prank(deployer);
        qm.updateQuota(Ether, 10 ether);

        vm.prank(bridge);
        qm.consumeQuota(Ether, 6 ether);
        assertEq(qm.availableQuota(Ether, 0), 4 ether);

        // Warp far beyond a single quota period (~100 years). The quota must be fully restored
        // and capped at the configured quota, and consumeQuota must keep working.
        vm.warp(block.timestamp + 36_500 days);
        assertEq(qm.availableQuota(Ether, 0), 10 ether);

        vm.prank(bridge);
        qm.consumeQuota(Ether, 10 ether);
        assertEq(qm.availableQuota(Ether, 0), 0);
    }

    function test_quota_manager_no_overflow_with_max_leap() public {
        address Ether = address(0);

        vm.prank(deployer);
        qm.updateQuota(Ether, type(uint104).max);

        // Set a non-zero `updatedAt` so the issuance branch (not the early return) is taken.
        vm.prank(bridge);
        qm.consumeQuota(Ether, 1);

        // A `_leap` near uint256 max must not overflow the `block.timestamp + _leap` addition.
        // The lookahead saturates at `quotaPeriod`, so the fully restored quota is reported.
        assertEq(qm.availableQuota(Ether, type(uint256).max), type(uint104).max);
        // Nor is a `_leap` whose low bits are all zero cut to zero.
        assertEq(qm.availableQuota(Ether, 1 << 160), type(uint104).max);
    }
}
