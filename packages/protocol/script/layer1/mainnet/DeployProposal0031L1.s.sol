// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console2 } from "forge-std/src/Script.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { LibL1Addrs } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetInbox } from "src/layer1/mainnet/MainnetInbox.sol";
import { ComposeVerifier } from "src/layer1/verifiers/compose/ComposeVerifier.sol";
import { SgxAndZkVerifier } from "src/layer1/verifiers/compose/SgxAndZkVerifier.sol";

/// @title DeployProposal0031L1
/// @notice Deploys the `SgxAndZkVerifier`, which accepts exactly one SGX proof plus one ZK proof,
/// and the `MainnetInbox` implementation that bakes it in as the proof verifier. Proposal0031
/// upgrades the mainnet inbox proxy to that implementation.
/// @dev Deploys new contracts only. It does not upgrade the proxy and does not call any
/// initializer.
///
/// The new verifier reuses the four sub-verifiers the live `ZkRequiredVerifier` wires
/// (`LibL1Addrs.SGXGETH_VERIFIER`, `SGXRETH_VERIFIER`, `RISC0_RETH_VERIFIER`,
/// `SP1_RETH_VERIFIER`); only the accepted combinations change. Before broadcasting, the script
/// reads those four back from the live `ZkRequiredVerifier`, and the other four inbox address
/// immutables back from the live proxy, so a drifted `LibL1Addrs` constant aborts the run. After
/// deploying, it checks the new verifier's sub-verifiers and requires the new implementation's
/// `getConfig()` to equal the live one in every field but `proofVerifier`.
///
/// `MainnetInbox` links `LibForcedInclusion` and `LibInboxSetup` (both have `public` functions)
/// through CREATE2, so the broadcast can hold library creates besides the verifier and the
/// implementation. Verify every create landed before writing the logged addresses anywhere.
/// @custom:security-contact security@taiko.xyz
contract DeployProposal0031L1 is Script {
    error ConfigMismatch();
    error LiveProxyMismatch();
    error VerifierMismatch();

    /// @notice Deploys the verifier and the implementation and logs both addresses.
    function run() external {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        require(privateKey != 0, "PRIVATE_KEY not set");

        IInbox.Config memory live = IInbox(LibL1Addrs.INBOX).getConfig();
        _checkLiveProxy(live);
        require(
            _wiresLiveSubVerifiers(ComposeVerifier(LibL1Addrs.ZK_REQUIRED_VERIFIER)),
            LiveProxyMismatch()
        );

        vm.startBroadcast(privateKey);
        SgxAndZkVerifier verifier = new SgxAndZkVerifier(
            LibL1Addrs.SGXGETH_VERIFIER,
            LibL1Addrs.SGXRETH_VERIFIER,
            LibL1Addrs.RISC0_RETH_VERIFIER,
            LibL1Addrs.SP1_RETH_VERIFIER
        );
        MainnetInbox inboxImpl = new MainnetInbox(
            address(verifier),
            LibL1Addrs.PRECONF_WHITELIST,
            LibL1Addrs.PROVER_WHITELIST,
            LibL1Addrs.SIGNAL_SERVICE,
            LibL1Addrs.TAIKO_TOKEN
        );
        vm.stopBroadcast();

        require(_wiresLiveSubVerifiers(verifier), VerifierMismatch());
        _checkConfig(inboxImpl.getConfig(), live, address(verifier));

        console2.log("SGX_AND_ZK_VERIFIER:", address(verifier));
        console2.log("MAINNET_INBOX_NEW_IMPL:", address(inboxImpl));
    }

    /// @dev Aborts unless the live proxy still uses `ZkRequiredVerifier` and answers the four other
    /// addresses this script compiles into the new implementation. Once the proxy has moved to a
    /// different verifier, the script refuses to run.
    /// @param _live The live proxy's configuration.
    function _checkLiveProxy(IInbox.Config memory _live) private pure {
        require(
            _live.proofVerifier == LibL1Addrs.ZK_REQUIRED_VERIFIER
                && _live.proposerChecker == LibL1Addrs.PRECONF_WHITELIST
                && _live.proverWhitelist == LibL1Addrs.PROVER_WHITELIST
                && _live.signalService == LibL1Addrs.SIGNAL_SERVICE
                && _live.bondToken == LibL1Addrs.TAIKO_TOKEN,
            LiveProxyMismatch()
        );
    }

    /// @dev Whether `_verifier` wires the four sub-verifiers in `LibL1Addrs`, each in its own slot.
    /// Run on the live `ZkRequiredVerifier` it pins the constants to what mainnet uses; run on the
    /// new verifier it catches a transposed constructor argument (all four are addresses, so a
    /// swapped pair compiles cleanly).
    /// @param _verifier The compose verifier to read.
    /// @return wires_ True if all four getters match.
    function _wiresLiveSubVerifiers(ComposeVerifier _verifier) private view returns (bool wires_) {
        wires_ = _verifier.sgxGethVerifier() == LibL1Addrs.SGXGETH_VERIFIER
            && _verifier.sgxRethVerifier() == LibL1Addrs.SGXRETH_VERIFIER
            && _verifier.risc0RethVerifier() == LibL1Addrs.RISC0_RETH_VERIFIER
            && _verifier.sp1RethVerifier() == LibL1Addrs.SP1_RETH_VERIFIER;
    }

    /// @dev Aborts unless the new implementation's configuration equals the live one in every field
    /// but `proofVerifier`, which must be the new verifier. Catches a transposed inbox constructor
    /// argument and any numeric constant in `MainnetInbox` that drifted from the live value.
    /// @param _new The freshly deployed implementation's configuration.
    /// @param _live The live proxy's configuration.
    /// @param _verifier The newly deployed `SgxAndZkVerifier`.
    function _checkConfig(
        IInbox.Config memory _new,
        IInbox.Config memory _live,
        address _verifier
    )
        private
        pure
    {
        require(_new.proofVerifier == _verifier, ConfigMismatch());

        // Normalise the one field that is meant to differ, then compare the rest in one go. `_new`
        // is the caller's own copy, so overwriting it here is local to this check.
        _new.proofVerifier = _live.proofVerifier;
        require(keccak256(abi.encode(_new)) == keccak256(abi.encode(_live)), ConfigMismatch());
    }
}
