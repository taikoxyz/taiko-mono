// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";

/// @dev Exposes the proposal builders with both release and stand-in addresses.
contract Proposal0029Harness is Proposal0029 {
    function l1Actions() external pure returns (Controller.Action[] memory actions_) {
        return buildL1Actions();
    }

    function l1Actions(
        address _taikoTokenImpl,
        address _bridgedErc20Impl
    )
        external
        pure
        returns (Controller.Action[] memory actions_)
    {
        return buildL1Actions(_taikoTokenImpl, _bridgedErc20Impl);
    }

    function l2Actions()
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions();
    }

    function l2Actions(address _bridgedErc20Impl)
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions(_bridgedErc20Impl);
    }
}

contract Proposal0029Test is Test {
    address private constant _TAIKO_TOKEN_IMPL = address(0x1001);
    address private constant _BRIDGED_ERC20_IMPL_L1 = address(0x1002);
    address private constant _BRIDGED_ERC20_IMPL_L2 = address(0x2001);

    Proposal0029Harness private _proposal;

    function setUp() external {
        _proposal = new Proposal0029Harness();
    }

    function test_buildL1Actions_UpgradesTaikoTokenAndRegistersBridgedERC20() external view {
        _assertL1Actions(
            _proposal.l1Actions(_TAIKO_TOKEN_IMPL, _BRIDGED_ERC20_IMPL_L1),
            _TAIKO_TOKEN_IMPL,
            _BRIDGED_ERC20_IMPL_L1
        );
    }

    function test_buildL2Actions_RegistersBridgedERC20() external view {
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            _proposal.l2Actions(_BRIDGED_ERC20_IMPL_L2);
        _assertL2Actions(executionId, gasLimit, actions, _BRIDGED_ERC20_IMPL_L2);
    }

    function test_buildL1Actions_RevertWhenTaikoTokenImplementationIsMissing() external {
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l1Actions(address(0), _BRIDGED_ERC20_IMPL_L1);
    }

    function test_buildL1Actions_RevertWhenBridgedERC20ImplementationIsMissing() external {
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l1Actions(_TAIKO_TOKEN_IMPL, address(0));
    }

    function test_buildL2Actions_RevertWhenBridgedERC20ImplementationIsMissing() external {
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l2Actions(address(0));
    }

    function test_buildL1Actions_UsesConfiguredImplementations() external {
        address taikoTokenImpl = _proposal.TAIKO_TOKEN_NEW_IMPL_L1();
        address bridgedErc20Impl = _proposal.BRIDGED_ERC20_NEW_IMPL_L1();
        if (taikoTokenImpl == address(0) || bridgedErc20Impl == address(0)) {
            vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
            _proposal.l1Actions();
            return;
        }

        _assertL1Actions(_proposal.l1Actions(), taikoTokenImpl, bridgedErc20Impl);
    }

    function test_buildL2Actions_UsesConfiguredImplementation() external {
        address bridgedErc20Impl = _proposal.BRIDGED_ERC20_NEW_IMPL_L2();
        if (bridgedErc20Impl == address(0)) {
            vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
            _proposal.l2Actions();
            return;
        }

        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            _proposal.l2Actions();
        _assertL2Actions(executionId, gasLimit, actions, bridgedErc20Impl);
    }

    function test_execute_L1ActionsPreserveInitializedTokenStateAndRegisterTemplate() external {
        // Place real proxies at the addresses used by the proposal's actions.
        vm.cloneAccount(
            address(
                new ERC1967Proxy(
                    address(new MainnetDAOController()),
                    abi.encodeCall(MainnetDAOController.init, (address(this)))
                )
            ),
            L1.DAO_CONTROLLER
        );
        vm.cloneAccount(
            address(
                new ERC1967Proxy(
                    address(new TaikoToken()),
                    abi.encodeCall(TaikoToken.init, (L1.DAO_CONTROLLER, address(this)))
                )
            ),
            L1.TAIKO_TOKEN
        );
        vm.cloneAccount(
            address(
                new ERC1967Proxy(
                    address(new DefaultResolver()),
                    abi.encodeCall(DefaultResolver.init, (L1.DAO_CONTROLLER))
                )
            ),
            L1.SHARED_RESOLVER
        );

        TaikoToken token = TaikoToken(L1.TAIKO_TOKEN);
        token.init2();
        uint256 balance = token.balanceOf(address(this));
        address taikoTokenImpl = address(new TaikoToken());
        address bridgedErc20Impl = address(new BridgedERC20V2(L1.ERC20_VAULT));

        MainnetDAOController(payable(L1.DAO_CONTROLLER))
            .execute(abi.encode(_proposal.l1Actions(taikoTokenImpl, bridgedErc20Impl)));

        assertEq(token.impl(), taikoTokenImpl);
        assertEq(token.owner(), L1.DAO_CONTROLLER);
        assertEq(token.balanceOf(address(this)), balance);
        assertEq(
            DefaultResolver(L1.SHARED_RESOLVER).resolve(1, LibNames.B_BRIDGED_ERC20, false),
            bridgedErc20Impl
        );
    }

    /// @dev Checks that the L1 token upgrade carries no initializer call and the resolver is local.
    /// @param _actions The DAO controller actions.
    /// @param _taikoTokenImpl The expected TaikoToken implementation.
    /// @param _bridgedErc20Impl The expected BridgedERC20V2 implementation.
    function _assertL1Actions(
        Controller.Action[] memory _actions,
        address _taikoTokenImpl,
        address _bridgedErc20Impl
    )
        private
        pure
    {
        assertEq(_actions.length, 2);
        assertEq(_actions[0].target, L1.TAIKO_TOKEN);
        assertEq(_actions[0].value, 0);
        assertEq(_actions[0].data, abi.encodeCall(UUPSUpgradeable.upgradeTo, (_taikoTokenImpl)));

        assertEq(_actions[1].target, L1.SHARED_RESOLVER);
        assertEq(_actions[1].value, 0);
        assertEq(
            _actions[1].data,
            abi.encodeCall(
                DefaultResolver.registerAddress, (1, LibNames.B_BRIDGED_ERC20, _bridgedErc20Impl)
            )
        );
    }

    /// @dev Checks the L2 message parameters and the registration on the Taiko resolver.
    /// @param _executionId The DelegateController execution ID.
    /// @param _gasLimit The bridge message gas limit.
    /// @param _actions The DelegateController actions.
    /// @param _bridgedErc20Impl The expected BridgedERC20V2 implementation.
    function _assertL2Actions(
        uint64 _executionId,
        uint32 _gasLimit,
        Controller.Action[] memory _actions,
        address _bridgedErc20Impl
    )
        private
        pure
    {
        assertEq(_executionId, 0);
        assertEq(_gasLimit, 5_000_000);
        assertEq(_actions.length, 1);
        assertEq(_actions[0].target, L2.SHARED_RESOLVER);
        assertEq(_actions[0].value, 0);
        assertEq(
            _actions[0].data,
            abi.encodeCall(
                DefaultResolver.registerAddress,
                (167_000, LibNames.B_BRIDGED_ERC20, _bridgedErc20Impl)
            )
        );
    }
}
