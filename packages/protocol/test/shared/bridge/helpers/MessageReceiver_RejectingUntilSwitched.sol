// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title MessageReceiver_RejectingUntilSwitched
/// @notice A message recipient that rejects Ether until it is told to accept it, so a delivery to
/// it first fails, which leaves the message RETRIABLE, and can later be made to succeed.
/// @custom:security-contact security@taiko.xyz
contract MessageReceiver_RejectingUntilSwitched {
    /// @notice Whether an Ether transfer to this contract reverts.
    bool public rejecting = true;

    /// @notice Sets whether an Ether transfer to this contract reverts.
    /// @param _rejecting True to reject Ether, false to accept it.
    function setRejecting(bool _rejecting) external {
        rejecting = _rejecting;
    }

    /// @notice Accepts Ether unless the contract is rejecting it.
    receive() external payable {
        require(!rejecting, "rejected");
    }
}
