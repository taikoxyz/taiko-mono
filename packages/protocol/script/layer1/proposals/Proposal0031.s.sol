// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0031 pnpm proposal`
// To dryrun the proposal on L1: `P=0031 pnpm proposal:dryrun:l1`
/// @title Proposal0031
/// @notice Upgrades the mainnet inbox to an implementation whose proof verifier is
/// `SgxAndZkVerifier`, which accepts exactly one SGX proof plus one ZK proof. The live
/// `ZkRequiredVerifier` also accepts a RISC0 proof plus an SP1 proof with no SGX proof.
/// @custom:security-contact security@taiko.xyz
contract Proposal0031 is BuildProposal {
    // Both are placeholders until `DeployProposal0031L1` runs on Ethereum mainnet.

    /// @dev The new implementation's `proofVerifier`. No action calls it.
    address public constant SGX_AND_ZK_VERIFIER = address(0);

    /// @dev Replaces `0xA18431d42C8dF9778905fBEa912aCF1881b49D2e`, installed by Proposal0026.
    address public constant MAINNET_INBOX_NEW_IMPL = address(0);

    error ImplementationNotDeployed();

    /// @dev Upgrades the inbox proxy. The new implementation differs from the live one only in
    /// the `proofVerifier` immutable and keeps the storage layout, so no initializer runs.
    /// @return actions_ The single L1 action.
    function buildL1Actions() internal pure override returns (Controller.Action[] memory actions_) {
        require(
            SGX_AND_ZK_VERIFIER != address(0) && MAINNET_INBOX_NEW_IMPL != address(0),
            ImplementationNotDeployed()
        );

        actions_ = new Controller.Action[](1);
        actions_[0] = buildUpgradeAction(L1.INBOX, MAINNET_INBOX_NEW_IMPL);
    }
}
