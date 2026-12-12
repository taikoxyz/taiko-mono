// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "./Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "./Proposal0030Tokens.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0030B pnpm proposal`
// To dryrun the proposal on L1: `P=0030B pnpm proposal:dryrun:l1`
// To dryrun the proposal on L2: `P=0030B pnpm proposal:dryrun:l2`
/// @title Proposal0030B
/// @notice Part B of Proposal0030: points all 32 BridgedERC20 proxies on Taiko at the ERC20Vault's
/// forwarder. Native USDC and bridged TAIKO are excluded (see `Proposal0030Tokens`). This part has
/// no L1 actions; its only L1 action is the `sendMessage` `BuildProposal` appends.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030B is Proposal0030Base {
    /// @dev The message gas limit. See Proposal0030.md for the measurement it is derived from.
    /// Higher than parts A and C: each `init2()` writes two fresh slots (the EIP-712 name and
    /// version), 30 in all, the one cost here that rises sharply if L2 adopts EIP-8037 before the
    /// message is relayed.
    uint32 public constant L2_GAS_LIMIT = 10_000_000;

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

        address[] memory erc20V1 = Tokens.l2Erc20V1();
        address[] memory erc20V2 = Tokens.l2Erc20V2();

        actions = new Controller.Action[](1 + erc20V1.length + erc20V2.length);
        uint256 next = _writeForwarderCheck(actions, 0, _forwarders.erc20, L2.ERC20_VAULT);
        next = _writeUpgradesWithInit2(actions, next, erc20V1, _forwarders.erc20);
        _writeUpgrades(actions, next, erc20V2, _forwarders.erc20);

        return (0, L2_GAS_LIMIT, actions);
    }
}
