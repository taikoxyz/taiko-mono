// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "./Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "./Proposal0030Tokens.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0030C pnpm proposal`
// To dryrun the proposal on L1: `P=0030C pnpm proposal:dryrun:l1`
// To dryrun the proposal on L2: `P=0030C pnpm proposal:dryrun:l2`
/// @title Proposal0030C
/// @notice Part C of Proposal0030: points all 61 BridgedERC721 proxies on Taiko at the
/// ERC721Vault's forwarder. This part has no L1 actions; its only L1 action is the `sendMessage`
/// `BuildProposal` appends.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030C is Proposal0030Base {
    /// @dev The message gas limit. See Proposal0030.md for the measurement it is derived from.
    uint32 public constant L2_GAS_LIMIT = 6_000_000;

    /// @inheritdoc Proposal0030Base
    function buildL1Actions(Forwarders memory)
        internal
        pure
        override
        returns (Controller.Action[] memory)
    {
        return new Controller.Action[](0);
    }

    /// @inheritdoc Proposal0030Base
    function buildL2Actions(Forwarders memory _forwarders)
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        _requireDeployed(_forwarders);

        address[] memory erc721 = Tokens.l2Erc721();

        actions = new Controller.Action[](1 + erc721.length);
        uint256 next = _writeForwarderCheck(actions, 0, _forwarders.erc721, L2.ERC721_VAULT);
        _writeUpgrades(actions, next, erc721, _forwarders.erc721);

        return (0, L2_GAS_LIMIT, actions);
    }
}
