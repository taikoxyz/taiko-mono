// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";

// To generate the proposal calldata: `P=0029 pnpm proposal`
// See Proposal0029.md for deployment, simulation, and relay commands.
/// @title Proposal0029
/// @notice Upgrades the L1 TaikoToken and registers the BridgedERC20V2 implementations
/// from PR #22449 for new bridged tokens on L1 and L2.
/// @custom:security-contact security@taiko.xyz
contract Proposal0029 is BuildProposal {
    // The codediff links compare each new implementation against the one the TaikoToken proxy
    // runs or the resolver registers today (`addr`).
    // `test_codediffLinks_NameTheNewImplementations` fails when a constant changes and its link,
    // here or in `Proposal0029.md`, does not.

    /// @dev Set to the TaikoToken implementation deployed by DeployProposal0029L1.
    /// https://codediff.taiko.xyz/?addr=0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=1
    address public constant TAIKO_TOKEN_NEW_IMPL_L1 = 0x9A871574295b07d00afDbC3c4cFe26D230fa7810;

    /// @dev Set to the template deployed by DeployProposal0029L1.
    /// https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=1
    address public constant BRIDGED_ERC20_NEW_IMPL_L1 = 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB;

    /// @dev Set to the template deployed by DeployProposal0029L2.
    /// https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0xd39600c0055AE6F6acbFcc6a70230837273031C0&chainid=167000
    address public constant BRIDGED_ERC20_NEW_IMPL_L2 = 0xd39600c0055AE6F6acbFcc6a70230837273031C0;

    /// @dev Builds the Ethereum mainnet actions using the configured implementations.
    /// @return actions_ The TaikoToken upgrade and bridged ERC20 registration.
    function buildL1Actions()
        internal
        pure
        virtual
        override
        returns (Controller.Action[] memory actions_)
    {
        return buildL1Actions(TAIKO_TOKEN_NEW_IMPL_L1, BRIDGED_ERC20_NEW_IMPL_L1);
    }

    /// @dev Builds the Ethereum mainnet actions. The TaikoToken proxy is already at version 2.
    /// @param _taikoTokenImpl The new implementation of the canonical TaikoToken proxy.
    /// @param _bridgedErc20Impl The template used for future bridged ERC20 proxies on L1.
    /// @return actions_ The TaikoToken upgrade and bridged ERC20 registration.
    function buildL1Actions(
        address _taikoTokenImpl,
        address _bridgedErc20Impl
    )
        internal
        pure
        returns (Controller.Action[] memory actions_)
    {
        require(
            _taikoTokenImpl != address(0) && _bridgedErc20Impl != address(0),
            ImplementationNotDeployed()
        );

        actions_ = new Controller.Action[](2);
        actions_[0] = buildUpgradeAction(L1.TAIKO_TOKEN, _taikoTokenImpl);
        actions_[1] = _registerBridgedERC20(L1.SHARED_RESOLVER, 1, _bridgedErc20Impl);
    }

    /// @dev Builds the Taiko mainnet action using the configured implementation.
    /// @return l2ExecutionId_ The DelegateController execution ID. Zero means unordered.
    /// @return l2GasLimit_ The gas limit for delivery of the governance message.
    /// @return actions_ The L2 bridged ERC20 registration.
    function buildL2Actions()
        internal
        pure
        virtual
        override
        returns (uint64 l2ExecutionId_, uint32 l2GasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions(BRIDGED_ERC20_NEW_IMPL_L2);
    }

    /// @dev Builds the Taiko mainnet action delivered to the DelegateController.
    /// @param _bridgedErc20Impl The template used for future bridged ERC20 proxies on L2.
    /// @return l2ExecutionId_ The DelegateController execution ID. Zero means unordered.
    /// @return l2GasLimit_ The gas limit for delivery of the governance message.
    /// @return actions_ The L2 bridged ERC20 registration.
    function buildL2Actions(address _bridgedErc20Impl)
        internal
        pure
        returns (uint64 l2ExecutionId_, uint32 l2GasLimit_, Controller.Action[] memory actions_)
    {
        require(_bridgedErc20Impl != address(0), ImplementationNotDeployed());

        l2ExecutionId_ = 0;
        l2GasLimit_ = 5_000_000;
        actions_ = new Controller.Action[](1);
        actions_[0] = _registerBridgedERC20(L2.SHARED_RESOLVER, 167_000, _bridgedErc20Impl);
    }

    /// @dev Encodes the registration of a chain's bridged ERC20 implementation.
    /// @param _resolver The shared resolver on that chain.
    /// @param _chainId The chain ID used by the local ERC20 vault's lookup.
    /// @param _bridgedErc20Impl The new implementation to register.
    /// @return action_ The resolver registration action.
    function _registerBridgedERC20(
        address _resolver,
        uint256 _chainId,
        address _bridgedErc20Impl
    )
        private
        pure
        returns (Controller.Action memory action_)
    {
        action_ = Controller.Action({
            target: _resolver,
            value: 0,
            data: abi.encodeCall(
                DefaultResolver.registerAddress,
                (_chainId, LibNames.B_BRIDGED_ERC20, _bridgedErc20Impl)
            )
        });
    }

    error ImplementationNotDeployed();
}
