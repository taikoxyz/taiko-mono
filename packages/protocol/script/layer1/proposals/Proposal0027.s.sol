// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0027 pnpm proposal`
// To dryrun the proposal on L1: `P=0027 pnpm proposal:dryrun:l1`
// To dryrun the proposal on L2: `P=0027 pnpm proposal:dryrun:l2`
// Audit report (AI audit by Claude: no Critical, High or Medium findings; 2 Low, 4 Informational),
// pinned to the reviewed version:
// https://github.com/taikoxyz/taiko-mono/blob/7a75ad15fa22d098bad285ffc4902e6b3e868d00/packages/protocol/audit/proposal0027-claude-audit.md
/// @title Proposal0027
/// @notice Upgrades both bridges from their Proposal0025 implementations. The release includes
/// #22431 (gas accounting), #22436 (read-only signal verification) and #22439 (zero-app verification
/// control).
/// @custom:security-contact security@taiko.xyz
contract Proposal0027 is BuildProposal {
    // The codediff links compare each new implementation against the one it replaces (`addr`),
    // which Proposal0025 installed and the proxy runs today.
    // `test_codediffLinks_NameTheNewImplementations` fails when a constant changes and its link,
    // here or in `Proposal0027.md`, does not.

    /// @dev Deployed by `DeployProposal0027L1` on Ethereum mainnet.
    /// https://codediff.taiko.xyz/?addr=0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6&newimpl=0x56438dC221456De95fBFAe0161AADF0384690882&chainid=1
    address public constant BRIDGE_NEW_IMPL_L1 = 0x56438dC221456De95fBFAe0161AADF0384690882;

    /// @dev Deployed by `DeployProposal0027L2` on Taiko mainnet.
    /// https://codediff.taiko.xyz/?addr=0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3&newimpl=0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64&chainid=167000
    address public constant BRIDGE_NEW_IMPL_L2 = 0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64;

    error ImplementationNotDeployed();

    function buildL1Actions() internal pure override returns (Controller.Action[] memory actions) {
        require(BRIDGE_NEW_IMPL_L1 != address(0), ImplementationNotDeployed());

        actions = new Controller.Action[](1);

        // 0: Upgrade the mainnet bridge. The new implementation is built with the resolver,
        // signal service, quota manager, pauser and `recallEnabled = false` the live one carries,
        // and the upgrade preserves the storage layout, so no initializer runs. The
        // `sendMessage` that `BuildProposal` appends after this action then leaves through the
        // new implementation in the same transaction it goes live, as in Proposal0024 and 0025.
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
        actions[0] = buildUpgradeAction(L2.BRIDGE, BRIDGE_NEW_IMPL_L2);
    }
}
