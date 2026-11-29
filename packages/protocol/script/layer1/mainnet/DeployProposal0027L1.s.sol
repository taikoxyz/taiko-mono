// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL1Addrs } from "src/layer1/mainnet/LibL1Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";

/// @title DeployProposal0027L1
/// @notice Deploys the L1 `Bridge` implementation that Proposal0027 upgrades the mainnet bridge
/// proxy to.
/// @dev Deploys a new implementation only. It does not upgrade the proxy and calls no
/// initializer.
///
/// The five constructor arguments reproduce the immutables the live implementation
/// (`0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6`, installed by Proposal0025) carries. The only
/// behavioural change over it is #22431: the message status is written before the relayer fee is
/// measured, and the forwarded-gas check runs before the invocation instead of after it.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0027L1 is Script {
    error ImmutableMismatch();
    error LiveProxyMismatch();

    /// @notice Deploys the implementation and logs the address Proposal0027 needs.
    function run() external {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        require(privateKey != 0, "PRIVATE_KEY not set");

        _checkLiveProxy();

        vm.startBroadcast(privateKey);
        Bridge bridgeImpl = new Bridge(
            LibL1Addrs.SHARED_RESOLVER,
            LibL1Addrs.SIGNAL_SERVICE,
            LibL1Addrs.QUOTA_MANAGER,
            LibL1Addrs.MULTISIG_ADMIN_TAIKO_ETH,
            false
        );
        vm.stopBroadcast();

        _checkImmutables(bridgeImpl);

        console2.log("BRIDGE_NEW_IMPL_L1:", address(bridgeImpl));
    }

    /// @dev Aborts unless the live bridge proxy answers what this script is about to bake in. The
    /// values become immutables, so a wrong constant would only surface once the proxy is pointed
    /// at the new implementation.
    function _checkLiveProxy() private view {
        require(_carriesMainnetImmutables(Bridge(payable(LibL1Addrs.BRIDGE))), LiveProxyMismatch());
    }

    /// @dev Aborts if a constructor argument landed in the wrong position. Four of the five are
    /// addresses, so a swapped pair compiles cleanly.
    /// @param _bridgeImpl The freshly deployed implementation.
    function _checkImmutables(Bridge _bridgeImpl) private view {
        require(_carriesMainnetImmutables(_bridgeImpl), ImmutableMismatch());
    }

    /// @dev Reads the five immutables of a bridge proxy or implementation.
    /// @param _bridge The bridge to read.
    /// @return True if `_bridge` carries the Ethereum mainnet immutables.
    function _carriesMainnetImmutables(Bridge _bridge) private view returns (bool) {
        return _bridge.resolver() == LibL1Addrs.SHARED_RESOLVER
            && address(_bridge.signalService()) == LibL1Addrs.SIGNAL_SERVICE
            && address(_bridge.quotaManager()) == LibL1Addrs.QUOTA_MANAGER
            && _bridge.pauser() == LibL1Addrs.MULTISIG_ADMIN_TAIKO_ETH && !_bridge.recallEnabled();
    }
}
