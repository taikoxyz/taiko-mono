// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Exposes the proposal builders with both release and stand-in addresses.
/// @custom:security-contact security@taiko.xyz
contract Proposal0029Harness is Proposal0029 {
    error NotSendMessage();

    function placeholdersPending() external pure returns (bool) {
        return TAIKO_TOKEN_NEW_IMPL_L1 == address(0) || BRIDGED_ERC20_NEW_IMPL_L1 == address(0)
            || BRIDGED_ERC20_NEW_IMPL_L2 == address(0);
    }

    /// @notice Runs the production builder and sends the DAO batch to the dryrun target.
    function exposedDryrunL1Actions() external {
        dryrunL1Actions();
    }

    /// @notice Decodes the bridge message in the DAO's last action.
    /// @param _data The action calldata containing the message.
    /// @return message_ The message passed to `sendMessage`.
    function decodeSendMessage(bytes calldata _data)
        external
        pure
        returns (IBridge.Message memory message_)
    {
        if (bytes4(_data[:4]) != IBridge.sendMessage.selector) revert NotSendMessage();
        return abi.decode(_data[4:], (IBridge.Message));
    }

    function l1Actions() external pure returns (Controller.Action[] memory actions_) {
        return buildL1Actions();
    }

    function l1Actions(
        address _taikoTokenImpl,
        address _bridgedErc20Impl
    )
        external
        pure
        returns (Controller.Action[] memory actions_)
    {
        return buildL1Actions(_taikoTokenImpl, _bridgedErc20Impl);
    }

    function l2Actions()
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions();
    }

    function l2Actions(address _bridgedErc20Impl)
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions(_bridgedErc20Impl);
    }
}
