// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { LibL1Addrs } from "src/layer1/mainnet/LibL1Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";

/// @title DeployProposal0030DL1
/// @notice Deploys the L1 `Bridge` implementation that Proposal0030D upgrades the mainnet bridge
/// proxy to.
/// @dev Deploys a new implementation only. It does not upgrade the proxy and calls no
/// initializer.
///
/// The first four constructor arguments reproduce the immutables the live implementation carries
/// (the resolver, signal service, quota manager and pauser). The fifth, `recallEnabled`, is
/// `true`: it turns `failMessage`, `recallMessage` and the FAILED branch of `retryMessage` back on.
///
/// The reason for the upgrade is the code, not the arguments: `Bridge.sol` differs from the build
/// Proposal0027 ships (`bd48a19f`) by the vault-lock check of taikoxyz/taiko-mono#22482, under
/// which a relayed delivery that fails while its recipient token vault is inside one of its
/// non-reentrant functions reverts with `B_RECIPIENT_LOCKED` instead of being recorded
/// `RETRIABLE`. Run this script from a commit that includes it.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0030DL1 is Script {
    error ImmutableMismatch();
    error LiveProxyMismatch();

    /// @notice Deploys the implementation and logs the address Proposal0030D needs.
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
            true
        );
        vm.stopBroadcast();

        _checkImmutables(bridgeImpl);

        console2.log("BRIDGE_NEW_IMPL_L1:", address(bridgeImpl));
    }

    /// @dev Aborts unless the live bridge proxy answers the four address immutables this script is
    /// about to bake in, with recalls still off. The values become immutables, so a wrong constant
    /// would only surface once the proxy is pointed at the new implementation.
    function _checkLiveProxy() private view {
        Bridge live = Bridge(payable(LibL1Addrs.BRIDGE));
        require(_carriesMainnetAddresses(live) && !live.recallEnabled(), LiveProxyMismatch());
    }

    /// @dev Aborts if a constructor argument landed in the wrong position. Four of the five are
    /// addresses, so a swapped pair compiles cleanly.
    /// @param _bridgeImpl The freshly deployed implementation.
    function _checkImmutables(Bridge _bridgeImpl) private view {
        require(
            _carriesMainnetAddresses(_bridgeImpl) && _bridgeImpl.recallEnabled(),
            ImmutableMismatch()
        );
    }

    /// @dev Reads the four address immutables of a bridge proxy or implementation.
    /// @param _bridge The bridge to read.
    /// @return True if `_bridge` carries the Ethereum mainnet addresses.
    function _carriesMainnetAddresses(Bridge _bridge) private view returns (bool) {
        return _bridge.resolver() == LibL1Addrs.SHARED_RESOLVER
            && address(_bridge.signalService()) == LibL1Addrs.SIGNAL_SERVICE
            && address(_bridge.quotaManager()) == LibL1Addrs.QUOTA_MANAGER
            && _bridge.pauser() == LibL1Addrs.MULTISIG_ADMIN_TAIKO_ETH;
    }
}
