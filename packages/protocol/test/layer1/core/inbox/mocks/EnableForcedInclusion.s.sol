// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ForcedInclusionInbox } from "./ForcedInclusionInbox.sol";
import { Script } from "forge-std/src/Script.sol";
import { Inbox } from "src/layer1/core/impl/Inbox.sol";

/// @dev Installs the forced inclusion fixture on the Go integration tests' local Anvil chain.
contract EnableForcedInclusion is Script {
    /// @notice Upgrades the test proxy without changing its configuration or queue.
    /// @param _inbox The local Inbox proxy.
    function run(Inbox _inbox) external {
        require(block.chainid == 32_301, NotGoTestChain());
        vm.startBroadcast();
        _inbox.upgradeTo(address(new ForcedInclusionInbox(_inbox.getConfig())));
        vm.stopBroadcast();
    }

    error NotGoTestChain();
}
