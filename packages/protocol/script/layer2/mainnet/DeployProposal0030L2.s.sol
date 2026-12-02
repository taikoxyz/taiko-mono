// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";

/// @title DeployProposal0030L2
/// @notice Deploys the three Taiko bridged-token implementations Proposal0030 upgrades the Taiko
/// proxies to. Each authorises minting and burning through its vault immutable, set to the vault
/// PROXY. Deploys only; the upgrades are DAO actions relayed to the DelegateController. Run with a
/// Foundry signer (`--account`, `--ledger`, ...):
///
///   FOUNDRY_PROFILE=layer2 forge script script/layer2/mainnet/DeployProposal0030L2.s.sol \
///     --rpc-url https://rpc.mainnet.taiko.xyz --broadcast --verify --account <signer>
///
/// Record the logged addresses in `Proposal0030Base`.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0030L2 is Script {
    error WrongChain();
    error ImmutableMismatch();

    /// @notice Deploys the implementations and logs them under their `Proposal0030Base` names.
    function run() external {
        require(block.chainid == 167_000, WrongChain());

        vm.startBroadcast();
        BridgedERC20V2 erc20 = new BridgedERC20V2(L2.ERC20_VAULT);
        BridgedERC721 erc721 = new BridgedERC721(L2.ERC721_VAULT);
        BridgedERC1155 erc1155 = new BridgedERC1155(L2.ERC1155_VAULT);
        vm.stopBroadcast();

        require(
            erc20.erc20Vault() == L2.ERC20_VAULT && erc721.erc721Vault() == L2.ERC721_VAULT
                && erc1155.erc1155Vault() == L2.ERC1155_VAULT,
            ImmutableMismatch()
        );

        console2.log("BRIDGED_ERC20_NEW_IMPL_L2:", address(erc20));
        console2.log("BRIDGED_ERC721_NEW_IMPL_L2:", address(erc721));
        console2.log("BRIDGED_ERC1155_NEW_IMPL_L2:", address(erc1155));
    }
}
