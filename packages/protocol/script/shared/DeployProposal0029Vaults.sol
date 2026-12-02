// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @notice Deploys and checks the three vault/token pairs used by Proposal0029.
/// @custom:security-contact security@taiko.xyz
abstract contract DeployProposal0029Vaults is Script {
    /// @dev Deploys token implementations bound to the proxies and vaults pointing back to them.
    /// @param _resolver Local shared resolver.
    /// @param _quotaManager Local ERC20 quota manager (zero on Taiko).
    /// @param _erc20Proxy Local ERC20 vault proxy.
    /// @param _erc721Proxy Local ERC721 vault proxy.
    /// @param _erc1155Proxy Local ERC1155 vault proxy.
    /// @return impls_ Addresses to record in the proposal for this chain.
    function _deployVaults(
        address _resolver,
        address _quotaManager,
        address _erc20Proxy,
        address _erc721Proxy,
        address _erc1155Proxy
    )
        internal
        returns (Proposal0029.VaultImplementations memory impls_)
    {
        BridgedERC20V2 token20 = new BridgedERC20V2(_erc20Proxy);
        BridgedERC721 token721 = new BridgedERC721(_erc721Proxy);
        BridgedERC1155 token1155 = new BridgedERC1155(_erc1155Proxy);
        ERC20Vault vault20 = new ERC20Vault(_resolver, _quotaManager, address(token20));
        ERC721Vault vault721 = new ERC721Vault(_resolver, address(token721));
        ERC1155Vault vault1155 = new ERC1155Vault(_resolver, address(token1155));

        require(
            vault20.implementation() == address(token20) && token20.erc20Vault() == _erc20Proxy
                && vault20.resolver() == _resolver
                && address(vault20.quotaManager()) == _quotaManager,
            ImmutableMismatch()
        );
        require(
            vault721.implementation() == address(token721) && token721.erc721Vault() == _erc721Proxy
                && vault721.resolver() == _resolver,
            ImmutableMismatch()
        );
        require(
            vault1155.implementation() == address(token1155)
                && token1155.erc1155Vault() == _erc1155Proxy && vault1155.resolver() == _resolver,
            ImmutableMismatch()
        );

        impls_ = Proposal0029.VaultImplementations({
            erc20Vault: address(vault20),
            erc721Vault: address(vault721),
            erc1155Vault: address(vault1155),
            bridgedERC20: address(token20),
            bridgedERC721: address(token721),
            bridgedERC1155: address(token1155)
        });
        console2.log("erc20Vault:", impls_.erc20Vault);
        console2.log("erc721Vault:", impls_.erc721Vault);
        console2.log("erc1155Vault:", impls_.erc1155Vault);
        console2.log("bridgedERC20:", impls_.bridgedERC20);
        console2.log("bridgedERC721:", impls_.bridgedERC721);
        console2.log("bridgedERC1155:", impls_.bridgedERC1155);
    }

    error ImmutableMismatch();
    error WrongChain();
}
