// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EssentialContract } from "src/shared/common/EssentialContract.sol";

/// @title EtnaInboxBootstrap
/// @notice The owner-only first implementation of the Etna Inbox proxy (spec 10 step 1).
/// @custom:security-contact security@taiko.xyz
contract EtnaInboxBootstrap is EssentialContract {
    /// @notice Sets the owner of the proxy.
    /// @param _owner The owner; `msg.sender` if zero.
    function init(address _owner) external initializer {
        __Essential_init(_owner);
    }

    /// @notice Returns whether the Etna Inbox is initialized; always false here.
    /// @return False.
    function isInitialized() external pure returns (bool) {
        return false;
    }
}
