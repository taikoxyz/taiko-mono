// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL2Addrs } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";

/// @title DeployProposal0027L2
/// @notice Deploys the L2 `Bridge` implementation that Proposal0027 upgrades the Taiko bridge
/// proxy to.
/// @dev Deploys a new implementation only. It does not upgrade the proxy and calls no
/// initializer.
///
/// The five constructor arguments reproduce the immutables the live implementation
/// (`0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3`, installed by Proposal0025) carries: the shared
/// resolver, the signal service, no quota manager, no pauser and `recallEnabled = false`. The
/// only behavioural change over it is #22431: the message status is written before the relayer
/// fee is measured, and the forwarded-gas check runs before the invocation instead of after it.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0027L2 is Script {
    error ImmutableMismatch();
    error LiveProxyMismatch();

    /// @notice Deploys the implementation and logs the address Proposal0027 needs.
    function run() external {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        require(privateKey != 0, "PRIVATE_KEY not set");

        _checkLiveProxy();

        vm.startBroadcast(privateKey);
        Bridge bridgeImpl = new Bridge(
            LibL2Addrs.SHARED_RESOLVER, LibL2Addrs.SIGNAL_SERVICE, address(0), address(0), false
        );
        vm.stopBroadcast();

        _checkImmutables(bridgeImpl);

        console2.log("BRIDGE_NEW_IMPL_L2:", address(bridgeImpl));
    }

    /// @dev Aborts unless the live bridge proxy answers what this script is about to bake in. The
    /// values become immutables, so a wrong constant would only surface once the proxy is pointed
    /// at the new implementation.
    function _checkLiveProxy() private view {
        require(_carriesMainnetImmutables(Bridge(payable(LibL2Addrs.BRIDGE))), LiveProxyMismatch());
    }

    /// @dev Aborts if a constructor argument landed in the wrong position.
    /// @param _bridgeImpl The freshly deployed implementation.
    function _checkImmutables(Bridge _bridgeImpl) private view {
        require(_carriesMainnetImmutables(_bridgeImpl), ImmutableMismatch());
    }

    /// @dev Reads the five immutables of a bridge proxy or implementation.
    /// @param _bridge The bridge to read.
    /// @return True if `_bridge` carries the Taiko mainnet immutables.
    function _carriesMainnetImmutables(Bridge _bridge) private view returns (bool) {
        return _bridge.resolver() == LibL2Addrs.SHARED_RESOLVER
            && address(_bridge.signalService()) == LibL2Addrs.SIGNAL_SERVICE
            && address(_bridge.quotaManager()) == address(0) && _bridge.pauser() == address(0)
            && !_bridge.recallEnabled();
    }
}
