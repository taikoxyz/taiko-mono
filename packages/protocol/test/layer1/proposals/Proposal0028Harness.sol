// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0028 } from "script/layer1/proposals/Proposal0028.s.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Exposes production builders without duplicating action construction or broadcasting.
contract Proposal0028Harness is Proposal0028 {
    /// @notice Returns the proposal's L1 actions.
    function exposedBuildL1Actions() external pure returns (Controller.Action[] memory actions_) {
        return buildL1Actions();
    }

    /// @notice Returns the proposal's L2 leg.
    function exposedBuildL2Actions()
        external
        pure
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions();
    }
}
