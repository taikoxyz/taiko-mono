// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0027Harness } from "./Proposal0027Harness.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0027 } from "script/layer1/proposals/Proposal0027.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @custom:security-contact security@taiko.xyz
contract Proposal0027Test is Test {
    address internal constant BRIDGE_NEW_IMPL_L1 = 0x1010101010101010101010101010101010101010;
    address internal constant BRIDGE_NEW_IMPL_L2 = 0x2020202020202020202020202020202020202020;

    // TODO(David C): once the implementations are deployed, set these to the same two addresses
    // as the constants in `Proposal0027.s.sol`. They are written out as literals rather than read
    // back from `Proposal0027`, so an edit to a constant there cannot be mirrored here.
    address internal constant DEPLOYED_BRIDGE_IMPL_L1 = address(0);
    address internal constant DEPLOYED_BRIDGE_IMPL_L2 = address(0);

    Proposal0027Harness internal proposal;

    function setUp() external {
        proposal = new Proposal0027Harness();
    }

    function test_buildL1Actions_EncodesTheBridgeUpgrade() external view {
        _assertL1Actions(proposal.exposedBuildL1Actions(BRIDGE_NEW_IMPL_L1), BRIDGE_NEW_IMPL_L1);
    }

    function test_buildL1Actions_RevertsWhileTheImplementationIsMissing() external {
        vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
        proposal.exposedBuildL1Actions(address(0));
    }

    function test_buildL2Actions_EncodesTheBridgeUpgrade() external view {
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            proposal.exposedBuildL2Actions(BRIDGE_NEW_IMPL_L2);

        assertEq(executionId, 0);
        assertEq(gasLimit, 5_000_000);
        _assertL2Actions(actions, BRIDGE_NEW_IMPL_L2);
    }

    function test_buildL2Actions_RevertsWhileTheImplementationIsMissing() external {
        vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
        proposal.exposedBuildL2Actions(address(0));
    }

    /// @dev The DAO executes the L1 action plus one `sendMessage` that `BuildProposal` appends,
    /// and the fork rehearsal executes exactly this batch. Pins its shape and the message it
    /// carries, decoded from the `sendMessage` calldata rather than rebuilt here.
    function test_buildAllActions_AppendsTheL2MessageAfterTheL1Action() external view {
        Controller.Action[] memory actions =
            proposal.exposedBuildAllActions(BRIDGE_NEW_IMPL_L1, BRIDGE_NEW_IMPL_L2);

        assertEq(actions.length, 2);
        Controller.Action[] memory l1Actions = new Controller.Action[](1);
        l1Actions[0] = actions[0];
        _assertL1Actions(l1Actions, BRIDGE_NEW_IMPL_L1);
        assertEq(actions[1].target, L1.BRIDGE);
        assertEq(actions[1].value, 0);

        IBridge.Message memory message = proposal.decodeSendMessage(actions[1].data);
        assertEq(message.srcOwner, L1.DAO_CONTROLLER);
        assertEq(message.destOwner, L2.PERMISSIONLESS_EXECUTOR);
        assertEq(message.destChainId, 167_000);
        assertEq(message.to, L2.DELEGATE_CONTROLLER);
        assertEq(message.gasLimit, 5_000_000);
        assertEq(message.value, 0);
        assertEq(message.fee, 0);

        (,, Controller.Action[] memory l2Actions) =
            proposal.exposedBuildL2Actions(BRIDGE_NEW_IMPL_L2);
        assertEq(
            message.data,
            abi.encodeCall(
                IMessageInvocable.onMessageInvocation,
                (abi.encodePacked(uint64(0), abi.encode(l2Actions)))
            )
        );

        // The L2 bridge charges 16 gas per byte of this, rounded up to 32 bytes, plus the message
        // overhead; the relayer budget pinned in `Proposal0027.md` is derived from this size.
        // Re-derive both together when the action list changes.
        assertEq(
            message.data.length, 388, "L2 message size moved; re-derive the pinned relayer budget"
        );
    }

    /// @dev Pins what the no-argument builders forward. While the constants in `Proposal0027.s.sol`
    /// are placeholders they must refuse to encode; once deployed, the forwarded addresses are
    /// the `DEPLOYED_*` literals above rather than reads of `Proposal0027`, so an edit to one of
    /// those constants cannot be mirrored here.
    function test_buildL1Actions_UsesDeployedImplementation() external {
        if (_placeholdersPending()) {
            vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
            proposal.exposedBuildL1Actions();
            return;
        }

        assertTrue(DEPLOYED_BRIDGE_IMPL_L1 != address(0), "fill in the DEPLOYED_* literals");
        _assertL1Actions(proposal.exposedBuildL1Actions(), DEPLOYED_BRIDGE_IMPL_L1);
    }

    function test_buildL2Actions_UsesDeployedImplementation() external {
        if (_placeholdersPending()) {
            vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
            proposal.exposedBuildL2Actions();
            return;
        }

        assertTrue(DEPLOYED_BRIDGE_IMPL_L2 != address(0), "fill in the DEPLOYED_* literals");
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            proposal.exposedBuildL2Actions();
        assertEq(executionId, 0);
        assertEq(gasLimit, 5_000_000);
        _assertL2Actions(actions, DEPLOYED_BRIDGE_IMPL_L2);
    }

    /// @dev The two constants are filled in together: a batch that upgrades one chain while the
    /// other leg still reverts cannot be built by accident.
    function test_placeholders_AreFilledInTogether() external view {
        assertEq(
            proposal.BRIDGE_NEW_IMPL_L1() == address(0),
            proposal.BRIDGE_NEW_IMPL_L2() == address(0),
            "fill in both Proposal0027 constants"
        );
    }

    /// @dev `Proposal0027.action.md` is the payload the DAO actually executes, and it is generated
    /// out-of-band by `P=0027 pnpm proposal`. Nothing else in the repository checks that it was
    /// regenerated after the proposal changed, so a stale file would present one set of actions
    /// for review while the code describes another. This compares the committed calldata against
    /// what the proposal builds right now, including the bridge message that wraps the L2 batch.
    /// Skipped, not failed, while the constants are placeholders: the file cannot exist before the
    /// implementations do, and the placeholder guard above is what pins that phase.
    function test_actionFileMatchesTheBuiltCalldata() external {
        if (_placeholdersPending()) {
            vm.skip(true, "Proposal0027 implementations are not deployed yet");
            return;
        }

        string memory file = vm.readFile("script/layer1/proposals/Proposal0027.action.md");

        // Split on the label rather than on backtick position: the file is prettier-formatted by
        // the pre-commit hook, so line breaks are not stable but the label is.
        string[] memory afterLabel = vm.split(file, "- Calldata: `");
        assertEq(afterLabel.length, 2, "action file has no single Calldata line");
        string memory committedHex = vm.split(afterLabel[1], "`")[0];

        assertEq(
            vm.parseBytes(committedHex),
            abi.encode(proposal.exposedBuildAllActions()),
            "Proposal0027.action.md is stale -- regenerate with `P=0027 pnpm proposal`"
        );

        // The generated header names the contract the calldata must be submitted to.
        assertTrue(
            vm.contains(file, vm.toString(L1.DAO_CONTROLLER)),
            "action file targets the wrong contract"
        );
    }

    function _placeholdersPending() internal view returns (bool) {
        return
            proposal.BRIDGE_NEW_IMPL_L1() == address(0)
                || proposal.BRIDGE_NEW_IMPL_L2() == address(0);
    }

    /// @dev The L1 leg: the bridge upgrade and nothing else.
    function _assertL1Actions(
        Controller.Action[] memory _actions,
        address _bridgeImpl
    )
        internal
        pure
    {
        assertEq(_actions.length, 1);
        _assertUpgrades(_actions[0], L1.BRIDGE, _bridgeImpl);
    }

    /// @dev The L2 leg: the bridge upgrade and nothing else.
    function _assertL2Actions(
        Controller.Action[] memory _actions,
        address _bridgeImpl
    )
        internal
        pure
    {
        assertEq(_actions.length, 1);
        _assertUpgrades(_actions[0], L2.BRIDGE, _bridgeImpl);
    }

    function _assertUpgrades(
        Controller.Action memory _action,
        address _proxy,
        address _newImpl
    )
        internal
        pure
    {
        assertEq(_action.target, _proxy);
        assertEq(_action.value, 0);
        assertEq(_action.data, abi.encodeCall(UUPSUpgradeable.upgradeTo, (_newImpl)));
    }
}
