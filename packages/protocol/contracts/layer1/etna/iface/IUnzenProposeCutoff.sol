// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IUnzenProposeCutoff
/// @notice The propose cutoff the upgraded Unzen Inbox exposes for `EtnaInbox.setOrigin`
/// (START-10-5d).
/// @custom:security-contact security@taiko.xyz
interface IUnzenProposeCutoff {
    /// @notice Returns the L1 timestamp from which `propose` reverts.
    /// @dev Zero means no cutoff is installed.
    /// @return The propose cutoff in L1 Unix seconds.
    function proposeCutoff() external view returns (uint48);
}
