// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030Base } from "./Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "./Proposal0030Tokens.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @title Proposal0030A
/// @notice Move 13 ERC20 and 9 ERC721 proxies on Ethereum and 19 ERC1155 proxies on Taiko
/// to their vaults' forwarders.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030A is Proposal0030Base {
    uint32 public constant L2_GAS_LIMIT = 6_000_000;

    /// @inheritdoc Proposal0030Base
    function buildL1Actions(Forwarders memory _forwarders)
        internal
        pure
        override
        returns (Controller.Action[] memory actions_)
    {
        _requireRecorded(_forwarders);

        address[] memory erc20V1 = Tokens.l1Erc20V1();
        address[] memory erc20V2 = Tokens.l1Erc20V2();
        address[] memory erc721 = Tokens.l1Erc721();

        actions_ = new Controller.Action[](2 + erc20V1.length + erc20V2.length + erc721.length);
        uint256 next = _writeForwarderCheck(actions_, 0, _forwarders.erc20, L1.ERC20_VAULT);
        next = _writeForwarderCheck(actions_, next, _forwarders.erc721, L1.ERC721_VAULT);
        next = _writeUpgradesWithInit2(actions_, next, erc20V1, _forwarders.erc20);
        next = _writeUpgrades(actions_, next, erc20V2, _forwarders.erc20);
        _writeUpgrades(actions_, next, erc721, _forwarders.erc721);
    }

    /// @inheritdoc Proposal0030Base
    function buildL2Actions(Forwarders memory _forwarders)
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        _requireRecorded(_forwarders);

        address[] memory erc1155 = Tokens.l2Erc1155();

        actions = new Controller.Action[](1 + erc1155.length);
        uint256 next = _writeForwarderCheck(actions, 0, _forwarders.erc1155, L2.ERC1155_VAULT);
        _writeUpgrades(actions, next, erc1155, _forwarders.erc1155);

        return (0, L2_GAS_LIMIT, actions);
    }
}
