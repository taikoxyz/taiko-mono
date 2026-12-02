// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "./Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "./Proposal0030Tokens.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0030A pnpm proposal`
// To dryrun the proposal on L1: `P=0030A pnpm proposal:dryrun:l1`
// To dryrun the proposal on L2: `P=0030A pnpm proposal:dryrun:l2`
/// @title Proposal0030A
/// @notice Part A of Proposal0030. On Ethereum it upgrades all 22 bridged-token proxies: the 13
/// BridgedERC20 proxies to the new `BridgedERC20V2` and the 9 BridgedERC721 proxies to the new
/// `BridgedERC721`. Ethereum has no bridged ERC1155. On Taiko it upgrades all 19 BridgedERC1155
/// proxies to the new `BridgedERC1155`.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030A is Proposal0030Base {
    /// @dev The message gas limit. See Proposal0030.md for the measurement it is derived from.
    uint32 public constant L2_GAS_LIMIT = 6_000_000;

    /// @inheritdoc Proposal0030Base
    function buildL1Actions(Implementations memory _impls)
        internal
        pure
        override
        returns (Controller.Action[] memory actions_)
    {
        _requireDeployed(_impls);

        address[] memory erc20V1 = Tokens.l1Erc20V1();
        address[] memory erc20V2 = Tokens.l1Erc20V2();
        address[] memory erc721 = Tokens.l1Erc721();

        actions_ = new Controller.Action[](erc20V1.length + erc20V2.length + erc721.length);
        uint256 next = _writeUpgradesWithInit2(actions_, 0, erc20V1, _impls.bridgedErc20);
        next = _writeUpgrades(actions_, next, erc20V2, _impls.bridgedErc20);
        _writeUpgrades(actions_, next, erc721, _impls.bridgedErc721);
    }

    /// @inheritdoc Proposal0030Base
    function buildL2Actions(Implementations memory _impls)
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        _requireDeployed(_impls);

        address[] memory erc1155 = Tokens.l2Erc1155();

        actions = new Controller.Action[](erc1155.length);
        _writeUpgrades(actions, 0, erc1155, _impls.bridgedErc1155);

        return (0, L2_GAS_LIMIT, actions);
    }
}
