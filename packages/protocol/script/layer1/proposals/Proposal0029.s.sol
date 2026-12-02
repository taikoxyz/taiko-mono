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

    /// @dev TaikoToken release from before #22460. See the deployment record for its exact build.
    /// https://codediff.taiko.xyz/?addr=0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=1
    address public constant TAIKO_TOKEN_NEW_IMPL_L1 = 0x9A871574295b07d00afDbC3c4cFe26D230fa7810;

    /// @dev Verified release addresses deployed by DeployProposal0029L1.
    /// @return impls_ The vault and bridged-token releases on L1.
    function _configuredVaultsL1() internal pure returns (VaultImplementations memory impls_) {
        return VaultImplementations({
            // https://codediff.taiko.xyz/?addr=0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92&newimpl=0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D&chainid=1
            erc20Vault: 0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D,
            // https://codediff.taiko.xyz/?addr=0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802&newimpl=0xF166BEEc87503e997c88b090605F25f31F65A628&chainid=1
            erc721Vault: 0xF166BEEc87503e997c88b090605F25f31F65A628,
            // https://codediff.taiko.xyz/?addr=0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E&newimpl=0xd1164BF04da699FAc42188D8a5d0561611850Ee8&chainid=1
            erc1155Vault: 0xd1164BF04da699FAc42188D8a5d0561611850Ee8,
            // https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1
            bridgedERC20: 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9,
            // https://codediff.taiko.xyz/?addr=0xD9c9dB7519011437C54BCD32495c0347A410bc4D&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=1
            bridgedERC721: 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A,
            // https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=1
            bridgedERC1155: 0x10050d29cD19a7B18D0A34106965FAf318694ABF
        });
    }

    /// @dev Verified release addresses deployed by DeployProposal0029L2.
    /// @return impls_ The vault and bridged-token releases on L2.
    function _configuredVaultsL2() internal pure returns (VaultImplementations memory impls_) {
        return VaultImplementations({
            // https://codediff.taiko.xyz/?addr=0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=167000
            erc20Vault: 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A,
            // https://codediff.taiko.xyz/?addr=0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=167000
            erc721Vault: 0x10050d29cD19a7B18D0A34106965FAf318694ABF,
            // https://codediff.taiko.xyz/?addr=0xe148CceFFcd5494301c20e047634995C60611e57&newimpl=0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D&chainid=167000
            erc1155Vault: 0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D,
            // https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000
            bridgedERC20: 0x9A871574295b07d00afDbC3c4cFe26D230fa7810,
            // https://codediff.taiko.xyz/?addr=0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=167000
            bridgedERC721: 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB,
            // https://codediff.taiko.xyz/?addr=0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=167000
            bridgedERC1155: 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9
        });
    }

    /// @inheritdoc BuildProposal
    function buildL1Actions() internal pure virtual override returns (Controller.Action[] memory) {
        return _buildL1Actions(TAIKO_TOKEN_NEW_IMPL_L1, _configuredVaultsL1());
    }

    /// @dev Builds the TaikoToken upgrade followed by the local vault actions.
    /// @param _token The new TaikoToken implementation.
    /// @param _impls The L1 release addresses.
    /// @return actions_ The ordered L1 actions.
    function _buildL1Actions(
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
        return _buildL2Actions(_configuredVaultsL2());
    }

    /// @dev Builds the unordered DelegateController batch.
    /// @param _impls The L2 release addresses.
    /// @return executionId_ Zero for unordered execution.
    /// @return gasLimit_ Gas limit for the governance message.
    /// @return actions_ The ordered L2 actions.
    function _buildL2Actions(VaultImplementations memory _impls)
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
