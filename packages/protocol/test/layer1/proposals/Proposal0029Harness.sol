// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Exposes the proposal builders with both release and stand-in addresses.
/// @custom:security-contact security@taiko.xyz
contract Proposal0029Harness is Proposal0029 {
    error NotSendMessage();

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

    /// @notice Reads the reviewed DAO action batch from the committed proposal file.
    /// @return batch_ The exact ABI-encoded controller actions.
    function committedCalldata() external view returns (bytes memory batch_) {
        string memory actionFile = vm.readFile("script/layer1/proposals/Proposal0029.action.md");
        string[] memory parts = vm.split(actionFile, "- Calldata: `");
        require(parts.length == 2, "expected one Calldata entry");
        return vm.parseBytes(vm.split(parts[1], "`")[0]);
    }

    /// @notice Returns the configured Ethereum vault and bridged-token implementations.
    /// @return impls_ The three vault implementations and their corresponding token implementations.
    function configuredL1() external pure returns (VaultImplementations memory impls_) {
        return _configuredVaultsL1();
    }

    /// @notice Returns the configured Taiko vault and bridged-token implementations.
    /// @return impls_ The three vault implementations and their corresponding token implementations.
    function configuredL2() external pure returns (VaultImplementations memory impls_) {
        return _configuredVaultsL2();
    }

    /// @notice Returns the L1 actions configured for the release.
    /// @return actions_ The L1 actions.
    function l1Actions() external pure returns (Controller.Action[] memory actions_) {
        return buildL1Actions();
    }

    /// @notice Builds L1 actions using supplied implementation addresses.
    /// @param _taikoTokenImpl The TaikoToken implementation.
    /// @param _impls The Ethereum vaults and their bridged-token implementations.
    /// @return actions_ The L1 actions.
    function l1Actions(
        address _taikoTokenImpl,
        VaultImplementations memory _impls
    )
        external
        pure
        returns (Controller.Action[] memory actions_)
    {
        return _buildL1Actions(_taikoTokenImpl, _impls);
    }

    /// @notice Returns the L2 actions configured for the release.
    /// @return executionId_ The governance execution ID.
    /// @return gasLimit_ The message gas limit.
    /// @return actions_ The L2 actions.
    function l2Actions()
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions();
    }

    /// @notice Builds L2 actions using supplied implementation addresses.
    /// @param _impls The Taiko vaults and their bridged-token implementations.
    /// @return executionId_ The governance execution ID.
    /// @return gasLimit_ The message gas limit.
    /// @return actions_ The L2 actions.
    function l2Actions(VaultImplementations memory _impls)
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return _buildL2Actions(_impls);
    }
}
