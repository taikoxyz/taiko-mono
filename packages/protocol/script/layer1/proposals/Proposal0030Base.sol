// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { Proposal0030Forwarders as Recorded } from "./Proposal0030Forwarders.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @title Proposal0030Base
/// @notice Builds the batches that move legacy token proxies to their vaults' forwarders.
/// @dev After Proposal0029, parts A, B and C can execute in any order. See Proposal0030.md.
/// @custom:security-contact security@taiko.xyz
abstract contract Proposal0030Base is BuildProposal {
    /// @dev One forwarder per vault on a single chain.
    struct Forwarders {
        address erc20;
        address erc721;
        address erc1155;
    }

    error ForwarderNotRecorded();

    /// @inheritdoc BuildProposal
    function buildL1Actions() internal pure override returns (Controller.Action[] memory) {
        return buildL1Actions(_l1Forwarders());
    }

    /// @inheritdoc BuildProposal
    function buildL2Actions()
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        return buildL2Actions(_l2Forwarders());
    }

    /// @notice Builds the Ethereum actions before the bridge message.
    /// @param _forwarders The Ethereum forwarders.
    /// @return The L1 actions, in execution order.
    function buildL1Actions(Forwarders memory _forwarders)
        internal
        pure
        virtual
        returns (Controller.Action[] memory);

    /// @notice Builds the Taiko batch and its message parameters.
    /// @param _forwarders The Taiko forwarders.
    /// @return l2ExecutionId The execution ID. Zero allows any relay order.
    /// @return l2GasLimit The message gas limit.
    /// @return actions The L2 actions, in execution order.
    function buildL2Actions(Forwarders memory _forwarders)
        internal
        pure
        virtual
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions);

    /// @return The recorded Ethereum forwarders.
    function _l1Forwarders() internal pure returns (Forwarders memory) {
        return Forwarders({
            erc20: Recorded.BRIDGED_ERC20_FORWARDER_L1,
            erc721: Recorded.BRIDGED_ERC721_FORWARDER_L1,
            erc1155: Recorded.BRIDGED_ERC1155_FORWARDER_L1
        });
    }

    /// @return The recorded Taiko forwarders.
    function _l2Forwarders() internal pure returns (Forwarders memory) {
        return Forwarders({
            erc20: Recorded.BRIDGED_ERC20_FORWARDER_L2,
            erc721: Recorded.BRIDGED_ERC721_FORWARDER_L2,
            erc1155: Recorded.BRIDGED_ERC1155_FORWARDER_L2
        });
    }

    /// @dev Require all three addresses even if this batch uses only one.
    /// @param _forwarders The forwarders to check.
    function _requireRecorded(Forwarders memory _forwarders) internal pure {
        require(
            _forwarders.erc20 != address(0) && _forwarders.erc721 != address(0)
                && _forwarders.erc1155 != address(0),
            ForwarderNotRecorded()
        );
    }

    /// @dev Check each forwarder before the first upgrade. A mismatched vault or a vault
    /// that lacks token logic reverts the batch.
    /// @param _actions The batch.
    /// @param _at The index to write.
    /// @param _forwarder The forwarder to check.
    /// @param _vault The expected beacon.
    /// @return next_ The next free index.
    function _writeForwarderCheck(
        Controller.Action[] memory _actions,
        uint256 _at,
        address _forwarder,
        address _vault
    )
        internal
        pure
        returns (uint256 next_)
    {
        _actions[_at] = Controller.Action({
            target: _forwarder,
            value: 0,
            data: abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_vault))
        });
        return _at + 1;
    }

    /// @dev Writes one `upgradeTo(_forwarder)` per proxy into `_actions`, starting at `_at`.
    /// @param _actions The batch.
    /// @param _at The first index to write.
    /// @param _proxies The proxies to upgrade, in order.
    /// @param _forwarder The target forwarder.
    /// @return next_ The next free index.
    function _writeUpgrades(
        Controller.Action[] memory _actions,
        uint256 _at,
        address[] memory _proxies,
        address _forwarder
    )
        internal
        pure
        returns (uint256 next_)
    {
        for (uint256 i; i < _proxies.length; ++i) {
            _actions[_at + i] = buildUpgradeAction(_proxies[i], _forwarder);
        }
        return _at + _proxies.length;
    }

    /// @dev Version-1 ERC20s need `init2()` to set the EIP-712 domain for `permit`.
    /// Calling it on a version-2 proxy reverts the batch.
    /// @param _actions The batch.
    /// @param _at The first index to write.
    /// @param _proxies The version-1 ERC20 proxies to upgrade, in order.
    /// @param _forwarder The ERC20 forwarder.
    /// @return next_ The next free index.
    function _writeUpgradesWithInit2(
        Controller.Action[] memory _actions,
        uint256 _at,
        address[] memory _proxies,
        address _forwarder
    )
        internal
        pure
        returns (uint256 next_)
    {
        bytes memory init2 = abi.encodeCall(BridgedERC20V2.init2, ());
        for (uint256 i; i < _proxies.length; ++i) {
            _actions[_at + i] = Controller.Action({
                target: _proxies[i],
                value: 0,
                data: abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_forwarder, init2))
            });
        }
        return _at + _proxies.length;
    }
}
