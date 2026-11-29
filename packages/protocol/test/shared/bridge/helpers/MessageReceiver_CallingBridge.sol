// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IMessageInvocable } from "src/shared/bridge/IBridge.sol";

/// @title MessageReceiver_CallingBridge
/// @notice A contract that, when it is invoked, sends a prepared list of calls to a bridge and
/// records how each of them ended. The bridge invokes it as the recipient of a message, and
/// anyone else invokes it through `callBridge`, for example the bridge's owner as one action of a
/// batch that a message makes it execute. Either way its calls reach the bridge while the bridge
/// is executing a message.
/// @custom:security-contact security@taiko.xyz
contract MessageReceiver_CallingBridge is IMessageInvocable {
    /// @notice The bridge the calls are sent to.
    address public immutable bridge;

    /// @dev The calldata of the calls to send.
    bytes[] private _calls;

    /// @dev Whether each call sent so far succeeded.
    bool[] private _succeeded;

    /// @dev What each call sent so far returned.
    bytes[] private _returndata;

    /// @param _bridge The bridge the calls are sent to.
    constructor(address _bridge) {
        bridge = _bridge;
    }

    /// @notice Sets the calls to send to the bridge on the next invocation.
    /// @param _payloads The calldata of each call, in the order in which they are sent.
    function arm(bytes[] calldata _payloads) external {
        delete _calls;
        for (uint256 i; i < _payloads.length; ++i) {
            _calls.push(_payloads[i]);
        }
    }

    /// @inheritdoc IMessageInvocable
    function onMessageInvocation(bytes calldata) external payable {
        _callBridge();
    }

    /// @notice Sends the prepared calls to the bridge.
    function callBridge() external {
        _callBridge();
    }

    /// @notice Returns the number of calls sent to the bridge so far.
    /// @return count_ The number of calls.
    function callCount() external view returns (uint256 count_) {
        count_ = _succeeded.length;
    }

    /// @notice Returns how a call to the bridge ended.
    /// @param _index The index of the call, in the order in which the calls were sent.
    /// @return succeeded_ Whether the call succeeded.
    /// @return returndata_ What the call returned.
    function outcome(uint256 _index)
        external
        view
        returns (bool succeeded_, bytes memory returndata_)
    {
        succeeded_ = _succeeded[_index];
        returndata_ = _returndata[_index];
    }

    /// @dev Sends every prepared call to the bridge and records its outcome.
    function _callBridge() private {
        for (uint256 i; i < _calls.length; ++i) {
            (bool succeeded, bytes memory returndata) = bridge.call(_calls[i]);
            _succeeded.push(succeeded);
            _returndata.push(returndata);
        }
    }
}
