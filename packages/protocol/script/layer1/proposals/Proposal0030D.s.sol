// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0030D pnpm proposal`
// To dryrun the proposal on L1: `P=0030D pnpm proposal:dryrun:l1`
// To dryrun the proposal on L2: `P=0030D pnpm proposal:dryrun:l2`
/// @title Proposal0030D
/// @notice Part D of Proposal0030. Re-enables message recalls on both bridges, so that a user can
/// cancel a withdrawal whose delivery failed: fail it on the destination chain, then recall it on
/// the source chain. Both bridges move to implementations built from the same `Bridge.sol` as
/// Proposal0027's, with `recallEnabled = true`; nothing else changes.
/// @dev A recall needs both bridges: `failMessage` (or a failing last-attempt `retryMessage`) on
/// the destination chain sends the failure signal, and `recallMessage` on the source chain
/// verifies it and refunds. With one bridge enabled and the other not, a message can be failed but
/// never recalled, so the two constants are filled in together.
///
/// Why: the bridge UI does not yet refuse a withdrawal above a token's quota. One above the full
/// quota can never be delivered, so its funds stay locked mid-flight unless it can be recalled.
/// Recalls stay enabled until the UI's quota check (taikoxyz/taiko-mono#22478) is in production.
///
/// Proposal0030D must execute after Proposal0027, whose implementations carry
/// `recallEnabled = false`: executed afterwards, Proposal0027 would switch recalls off again. See
/// Proposal0030.md for that ordering and for the quota analysis.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030D is BuildProposal {
    // The codediff links compare each new implementation against the one Proposal0027 installs
    // (`addr`), which the proxy runs once Proposal0027 executes. They are added together with the
    // constants, once `DeployProposal0030DL1` and `DeployProposal0030DL2` have run.
    //
    // TODO(David C): deploy both implementations with `DeployProposal0030DL1` (Ethereum) and
    // `DeployProposal0030DL2` (Taiko), following "Before Submitting Part D" in Proposal0030.md.
    // Then set the two constants below, add their codediff links here and in Proposal0030.md, set
    // the `DEPLOYED_*` literals in `Proposal0030D.t.sol`, and run `P=0030D pnpm proposal`.

    /// @dev Deployed by `DeployProposal0030DL1` on Ethereum mainnet. Zero until it is.
    address public constant BRIDGE_NEW_IMPL_L1 = address(0);

    /// @dev Deployed by `DeployProposal0030DL2` on Taiko mainnet. Zero until it is.
    address public constant BRIDGE_NEW_IMPL_L2 = address(0);

    /// @dev The gas limit of the L1 to L2 message, the same as Proposal0027's for the same one
    /// action: the relayer invocation budget is 4,186,688 gas, which `Proposal0030DFork.t.sol`
    /// checks the self-upgrade fits.
    uint32 public constant L2_GAS_LIMIT = 5_000_000;

    error ImplementationNotDeployed();

    function buildL1Actions() internal pure override returns (Controller.Action[] memory actions) {
        require(BRIDGE_NEW_IMPL_L1 != address(0), ImplementationNotDeployed());

        actions = new Controller.Action[](1);

        // 0: Upgrade the mainnet bridge. The new implementation carries the resolver, signal
        // service, quota manager and pauser the live one does, with `recallEnabled = true`, and the
        // upgrade preserves the storage layout, so no initializer runs. The `sendMessage` that
        // `BuildProposal` appends after this action leaves through the new implementation.
        actions[0] = buildUpgradeAction(L1.BRIDGE, BRIDGE_NEW_IMPL_L1);
    }

    function buildL2Actions()
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        require(BRIDGE_NEW_IMPL_L2 != address(0), ImplementationNotDeployed());

        l2ExecutionId = 0;
        l2GasLimit = L2_GAS_LIMIT;
        actions = new Controller.Action[](1);

        // 0: Upgrade the L2 bridge from inside its own processMessage frame, as Proposal0024, 0025
        // and 0027 do: _authorizeUpgrade carries no reentrancy guard, the DelegateController reads
        // the call context before executing actions, and the outgoing and incoming implementations
        // keep the call context and the reentrancy lock in the same transient slots and the message
        // status in the same storage slot. It is the only action, so the batch makes no further call
        // after the bridge's code has been swapped under its frame.
        actions[0] = buildUpgradeAction(L2.BRIDGE, BRIDGE_NEW_IMPL_L2);
    }
}
