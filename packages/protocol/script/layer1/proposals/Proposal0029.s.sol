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
/// @notice Upgrades TaikoToken and installs vault-backed beacons on Ethereum and Taiko.
/// @custom:security-contact security@taiko.xyz
contract Proposal0029 is BuildProposal {
    struct VaultImplementations {
        address erc20Vault;
        address erc721Vault;
        address erc1155Vault;
        address bridgedERC20;
        address bridgedERC721;
        address bridgedERC1155;
    }

    /// @dev Previously deployed TaikoToken release.
    /// https://codediff.taiko.xyz/?addr=0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=1
    address public constant TAIKO_TOKEN_NEW_IMPL_L1 = 0x9A871574295b07d00afDbC3c4cFe26D230fa7810;

    /// @dev Fill in the six addresses logged by DeployProposal0029L1 after deployment.
    /// @return impls_ The vault and bridged-token releases on L1.
    function configuredVaultsL1() internal pure returns (VaultImplementations memory impls_) {
        return VaultImplementations({
            erc20Vault: address(0),
            erc721Vault: address(0),
            erc1155Vault: address(0),
            bridgedERC20: address(0),
            bridgedERC721: address(0),
            bridgedERC1155: address(0)
        });
    }

    /// @dev Fill in the six addresses logged by DeployProposal0029L2 after deployment.
    /// @return impls_ The vault and bridged-token releases on L2.
    function configuredVaultsL2() internal pure returns (VaultImplementations memory impls_) {
        return VaultImplementations({
            erc20Vault: address(0),
            erc721Vault: address(0),
            erc1155Vault: address(0),
            bridgedERC20: address(0),
            bridgedERC721: address(0),
            bridgedERC1155: address(0)
        });
    }

    /// @inheritdoc BuildProposal
    function buildL1Actions() internal pure virtual override returns (Controller.Action[] memory) {
        return buildL1Actions(TAIKO_TOKEN_NEW_IMPL_L1, configuredVaultsL1());
    }

    /// @dev Builds the TaikoToken upgrade followed by the local vault actions.
    /// @param _token The new TaikoToken implementation.
    /// @param _impls The L1 release addresses.
    /// @return actions_ The ordered L1 actions.
    function buildL1Actions(
        address _token,
        VaultImplementations memory _impls
    )
        internal
        pure
        returns (Controller.Action[] memory actions_)
    {
        require(_token != address(0), ImplementationNotDeployed());
        actions_ = new Controller.Action[](7);
        actions_[0] = buildUpgradeAction(L1.TAIKO_TOKEN, _token);
        _setVaultActions(
            actions_,
            1,
            1,
            L1.SHARED_RESOLVER,
            [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT],
            _impls
        );
    }

    /// @inheritdoc BuildProposal
    function buildL2Actions()
        internal
        pure
        virtual
        override
        returns (uint64, uint32, Controller.Action[] memory)
    {
        return buildL2Actions(configuredVaultsL2());
    }

    /// @dev Builds the unordered DelegateController batch.
    /// @param _impls The L2 release addresses.
    /// @return executionId_ Zero for unordered execution.
    /// @return gasLimit_ Gas limit for the governance message.
    /// @return actions_ The ordered L2 actions.
    function buildL2Actions(VaultImplementations memory _impls)
        internal
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        actions_ = new Controller.Action[](6);
        _setVaultActions(
            actions_,
            0,
            167_000,
            L2.SHARED_RESOLVER,
            [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT],
            _impls
        );
        return (0, 5_000_000, actions_);
    }

    /// @dev Switches all three vaults to their immutable implementations before clearing names.
    /// @param _actions The destination batch.
    /// @param _offset Index of the first vault action.
    /// @param _chainId Local resolver namespace.
    /// @param _resolver Local shared resolver.
    /// @param _proxies Local ERC20, ERC721 and ERC1155 vault proxies in order.
    /// @param _impls The six release addresses for this chain.
    function _setVaultActions(
        Controller.Action[] memory _actions,
        uint256 _offset,
        uint256 _chainId,
        address _resolver,
        address[3] memory _proxies,
        VaultImplementations memory _impls
    )
        private
        pure
    {
        require(
            _impls.erc20Vault != address(0) && _impls.erc721Vault != address(0)
                && _impls.erc1155Vault != address(0) && _impls.bridgedERC20 != address(0)
                && _impls.bridgedERC721 != address(0) && _impls.bridgedERC1155 != address(0),
            ImplementationNotDeployed()
        );

        _actions[_offset] = buildUpgradeAction(_proxies[0], _impls.erc20Vault);
        _actions[_offset + 1] = buildUpgradeAction(_proxies[1], _impls.erc721Vault);
        _actions[_offset + 2] = buildUpgradeAction(_proxies[2], _impls.erc1155Vault);
        bytes32[3] memory names =
            [LibNames.B_BRIDGED_ERC20, LibNames.B_BRIDGED_ERC721, LibNames.B_BRIDGED_ERC1155];
        for (uint256 i; i < names.length; ++i) {
            _actions[_offset + 3 + i] = Controller.Action({
                target: _resolver,
                value: 0,
                data: abi.encodeCall(
                    DefaultResolver.registerAddress, (_chainId, names[i], address(0))
                )
            });
        }
    }

    error ImplementationNotDeployed();
}
