// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ERC20VotesUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20VotesUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test } from "forge-std/src/Test.sol";
import {
    DeploySimpleTokenUnlock2026
} from "script/layer1/mainnet/DeploySimpleTokenUnlock2026.s.sol";
import { SimpleTokenUnlock2026 } from "src/layer1/team/SimpleTokenUnlock2026.sol";

/// @notice Runs DeploySimpleTokenUnlock2026 against a mainnet fork and checks the deployed proxies.
/// @dev Skipped unless `L1_FORK_URL` is set, because CI configures no RPC endpoints. Run with:
///
///   L1_FORK_URL=<l1 rpc> FOUNDRY_PROFILE=layer1 forge test \
///     --match-contract SimpleTokenUnlock2026ForkTest -vv
contract SimpleTokenUnlock2026ForkTest is Test {
    address private constant _TAIKO = 0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800;
    address private constant _OWNER = 0x9CBeE534B5D8a6280e01a14844Ee8aF350399C7F;
    uint256 private constant _UNLOCK_AT = 1_811_808_000; // 1 Jun 2027, 00:00:00 UTC

    DeploySimpleTokenUnlock2026 private _script;
    address private _impl;
    address[] private _proxies;
    address[] private _recipients;
    address private _granter = makeAddr("granter");

    function setUp() public {
        string memory url = vm.envOr("L1_FORK_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, "L1_FORK_URL is not set");
            return;
        }
        vm.createSelectFork(url);

        // Throwaway deployer key for the rehearsal; BaseScript reads it at construction.
        vm.setEnv("PRIVATE_KEY", vm.toString(uint256(0xA11CE)));
        _script = new DeploySimpleTokenUnlock2026();
        (_impl, _proxies) = _script.run();
        _recipients = _script.getRecipients();
    }

    function test_run_DeploysOneInitializedProxyPerRecipient() external view {
        assertEq(_proxies.length, 5);
        assertEq(_recipients.length, 5);

        for (uint256 i; i < _proxies.length; ++i) {
            SimpleTokenUnlock2026 unlock = SimpleTokenUnlock2026(_proxies[i]);
            assertEq(unlock.impl(), _impl, "impl");
            assertEq(unlock.owner(), _OWNER, "owner");
            assertEq(unlock.pendingOwner(), address(0), "pendingOwner");
            assertEq(unlock.recipient(), _recipients[i], "recipient");
            assertEq(unlock.amountGranted(), 0, "amountGranted");
            assertEq(unlock.canWithdraw(), 0, "canWithdraw");
            assertFalse(unlock.paused(), "paused");
            assertEq(
                ERC20VotesUpgradeable(_TAIKO).delegates(_proxies[i]), _recipients[i], "delegate"
            );
        }
    }

    function test_run_UnlocksOnFirstOfJune2027() external {
        SimpleTokenUnlock2026 unlock = SimpleTokenUnlock2026(_proxies[0]);
        assertEq(uint256(unlock.GRANT_TIMESTAMP()) + unlock.SIX_MONTHS(), _UNLOCK_AT);
    }

    function test_withdraw_RevertWhen_BeforeUnlock() external {
        SimpleTokenUnlock2026 unlock = _grant(0, 1000 ether);

        vm.warp(_UNLOCK_AT - 1);
        assertEq(unlock.canWithdraw(), 0);
        vm.prank(_recipients[0]);
        vm.expectRevert(SimpleTokenUnlock2026.NOT_WITHDRAWABLE.selector);
        unlock.withdraw(address(0));
    }

    function test_withdraw_SendsAllAfterUnlock() external {
        SimpleTokenUnlock2026 unlock = _grant(0, 1000 ether);
        uint256 balanceBefore = IERC20(_TAIKO).balanceOf(_recipients[0]);

        vm.warp(_UNLOCK_AT);
        assertEq(unlock.canWithdraw(), 1000 ether);
        vm.prank(_recipients[0]);
        unlock.withdraw(address(0));

        assertEq(IERC20(_TAIKO).balanceOf(_recipients[0]) - balanceBefore, 1000 ether);
        assertEq(IERC20(_TAIKO).balanceOf(address(unlock)), 0);
        assertEq(unlock.amountGranted(), 0);
    }

    function test_withdraw_RevertWhen_CallerIsNotRecipient() external {
        SimpleTokenUnlock2026 unlock = _grant(0, 1000 ether);

        vm.warp(_UNLOCK_AT);
        vm.prank(_OWNER);
        vm.expectRevert(SimpleTokenUnlock2026.PERMISSION_DENIED.selector);
        unlock.withdraw(_OWNER);
    }

    function test_init_RevertWhen_CalledAgain() external {
        vm.expectRevert("Initializable: contract is already initialized");
        SimpleTokenUnlock2026(_proxies[0]).init(_OWNER, _granter);

        vm.expectRevert("Initializable: contract is already initialized");
        SimpleTokenUnlock2026(_impl).init(_OWNER, _granter);
    }

    function _grant(
        uint256 _i,
        uint128 _amount
    )
        private
        returns (SimpleTokenUnlock2026 unlock_)
    {
        unlock_ = SimpleTokenUnlock2026(_proxies[_i]);
        deal(_TAIKO, _granter, _amount);
        vm.startPrank(_granter);
        IERC20(_TAIKO).approve(address(unlock_), _amount);
        unlock_.grant(_amount);
        vm.stopPrank();
        assertEq(unlock_.amountGranted(), _amount);
        assertEq(IERC20(_TAIKO).balanceOf(address(unlock_)), _amount);
    }
}
