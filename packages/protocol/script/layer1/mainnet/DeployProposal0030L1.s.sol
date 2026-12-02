// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";

/// @title DeployProposal0030L1
/// @notice Deploys the three Ethereum bridged-token implementations Proposal0030 upgrades the
/// Ethereum proxies to. Each authorises minting and burning through its vault immutable, set to
/// the vault PROXY so the tokens survive future vault upgrades. Deploys only; the upgrades are DAO
/// actions. Run with a Foundry signer (`--account`, `--ledger`, ...):
///
///   FOUNDRY_PROFILE=layer1 forge script script/layer1/mainnet/DeployProposal0030L1.s.sol \
///     --rpc-url <l1 rpc> --broadcast --verify --account <signer>
///
/// Record the logged addresses in `Proposal0030Base`.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0030L1 is Script {
    error WrongChain();
    error ImmutableMismatch();

    /// @notice Deploys the implementations and logs them under their `Proposal0030Base` names.
    function run() external {
        require(block.chainid == 1, WrongChain());

        vm.startBroadcast();
        BridgedERC20V2 erc20 = new BridgedERC20V2(L1.ERC20_VAULT);
        BridgedERC721 erc721 = new BridgedERC721(L1.ERC721_VAULT);
        BridgedERC1155 erc1155 = new BridgedERC1155(L1.ERC1155_VAULT);
        vm.stopBroadcast();

        require(
            erc20.erc20Vault() == L1.ERC20_VAULT && erc721.erc721Vault() == L1.ERC721_VAULT
                && erc1155.erc1155Vault() == L1.ERC1155_VAULT,
            ImmutableMismatch()
        );

        console2.log("BRIDGED_ERC20_NEW_IMPL_L1:", address(erc20));
        console2.log("BRIDGED_ERC721_NEW_IMPL_L1:", address(erc721));
        console2.log("BRIDGED_ERC1155_NEW_IMPL_L1:", address(erc1155));
    }
}
