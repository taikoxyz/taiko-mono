// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0027 pnpm proposal`
// To dryrun the proposal on L1: `P=0027 pnpm proposal:dryrun:l1`
// To dryrun the proposal on L2: `P=0027 pnpm proposal:dryrun:l2`
/// @title Proposal0027
/// @notice Upgrades the bridge on L1 and L2 to implementations built after #22431, which prepares
/// the bridge's gas accounting for Amsterdam: the message status is written before the relayer fee
/// is measured, and a relayer must supply enough gas to forward a message's whole invocation budget
/// to a recipient that has code. Executes after Proposal0025, which installs the implementations
/// these replace.
/// @custom:security-contact security@taiko.xyz
contract Proposal0027 is BuildProposal {
    // TODO(David C): deploy the two `Bridge` implementations and fill in the constants below.
    //
    // 1. L1: run `DeployProposal0027L1` (script/layer1/mainnet) on Ethereum mainnet and set
    //    `BRIDGE_NEW_IMPL_L1` to the address it logs.
    // 2. L2: run `DeployProposal0027L2` (script/layer2/mainnet) on Taiko mainnet and set
    //    `BRIDGE_NEW_IMPL_L2` to the address it logs.
    // 3. Set the `DEPLOYED_*` literals in `test/layer1/proposals/Proposal0027.t.sol` to the same
    //    two addresses, fill in the codediff links below and the deployed addresses in
    //    `Proposal0027.md`, then generate `Proposal0027.action.md` with `P=0027 pnpm proposal`.
    //
    // While either constant is zero the builders revert with `ImplementationNotDeployed`, so no
    // action data can be printed or dry-run against a placeholder.

    /// @dev To be deployed by `DeployProposal0027L1` on Ethereum mainnet. Replaces
    /// `0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6`, which Proposal0025 installed.
    /// https://codediff.taiko.xyz/?addr=0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6&newimpl=<BRIDGE_NEW_IMPL_L1>&chainid=1
    address public constant BRIDGE_NEW_IMPL_L1 = address(0);

    /// @dev To be deployed by `DeployProposal0027L2` on Taiko mainnet. Replaces
    /// `0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3`, which Proposal0025 installed.
    /// https://codediff.taiko.xyz/?addr=0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3&newimpl=<BRIDGE_NEW_IMPL_L2>&chainid=167000
    address public constant BRIDGE_NEW_IMPL_L2 = address(0);

    error ImplementationNotDeployed();

    function buildL1Actions() internal pure override returns (Controller.Action[] memory actions) {
        return buildL1Actions(BRIDGE_NEW_IMPL_L1);
    }

    /// @dev Encodes the L1 leg against an injectable address so tests can assert the encoding
    /// while the constant above is still a placeholder.
    /// @param _bridgeImpl The `Bridge` implementation the L1 bridge proxy upgrades to.
    /// @return actions The single L1 action.
    function buildL1Actions(address _bridgeImpl)
        internal
        pure
        returns (Controller.Action[] memory actions)
    {
        require(_bridgeImpl != address(0), ImplementationNotDeployed());

        actions = new Controller.Action[](1);

        // 0: Upgrade the mainnet bridge. The new implementation is built with the resolver,
        // signal service, quota manager, pauser and `recallEnabled = false` the live one carries,
        // and #22431 adds, removes or moves no storage variable, so no initializer runs. The
        // `sendMessage` that `BuildProposal` appends after this action then leaves through the
        // new implementation in the same transaction it goes live, as in Proposal0024 and 0025.
        actions[0] = buildUpgradeAction(L1.BRIDGE, _bridgeImpl);
    }

    function buildL2Actions()
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        return buildL2Actions(BRIDGE_NEW_IMPL_L2);
    }

    /// @dev Encodes the L2 leg against an injectable address, for the same reason as the L1
    /// overload.
    /// @param _bridgeImpl The `Bridge` implementation the L2 bridge proxy upgrades to.
    /// @return l2ExecutionId The DelegateController execution id; zero means unordered.
    /// @return l2GasLimit The gas limit carried by the L1 to L2 message.
    /// @return actions The single L2 action.
    function buildL2Actions(address _bridgeImpl)
        internal
        pure
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        require(_bridgeImpl != address(0), ImplementationNotDeployed());

        l2ExecutionId = 0;
        l2GasLimit = 5_000_000;
        actions = new Controller.Action[](1);

        // 0: Upgrade the L2 bridge. This executes inside the bridge's own processMessage frame,
        // which is safe for the same reasons as in Proposal0024 and 0025: _authorizeUpgrade
        // carries no reentrancy guard, the DelegateController reads the call context before
        // executing actions, and the outgoing and incoming implementations keep the call context
        // and the reentrancy lock in the same transient slots and the message status in the same
        // storage slot. It is the only action, so the batch makes no further call after the
        // bridge's own code has been swapped under its frame. The outgoing implementation
        // finishes the frame, so this message is still processed under the old gas rules.
        actions[0] = buildUpgradeAction(L2.BRIDGE, _bridgeImpl);
    }
}
