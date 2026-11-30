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

/// @dev Stands in for the DAO controller and records the batch handed to its `dryrun`.
contract Proposal0027DryrunRecorder {
    bytes public batch;

    function dryrun(bytes calldata _batch) external {
        batch = _batch;
    }
}

/// @custom:security-contact security@taiko.xyz
contract Proposal0027Test is Test {
    address internal constant STAND_IN_BRIDGE_IMPL_L1 = 0x1010101010101010101010101010101010101010;
    address internal constant STAND_IN_BRIDGE_IMPL_L2 = 0x2020202020202020202020202020202020202020;

    // The same two addresses as the constants in `Proposal0027.s.sol`, written out as literals
    // rather than read back from `Proposal0027`, so an edit to a constant there cannot be mirrored
    // here.
    address internal constant DEPLOYED_BRIDGE_IMPL_L1 = 0x56438dC221456De95fBFAe0161AADF0384690882;
    address internal constant DEPLOYED_BRIDGE_IMPL_L2 = 0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64;

    // The implementations Proposal0025 installed, which this proposal replaces: the `addr` of the
    // codediff links.
    address internal constant OUTGOING_BRIDGE_IMPL_L1 = 0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6;
    address internal constant OUTGOING_BRIDGE_IMPL_L2 = 0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3;

    Proposal0027Harness internal proposal;

    function setUp() external {
        proposal = new Proposal0027Harness();
    }

    /// @dev While the constants in `Proposal0027.s.sol` are placeholders the builders must refuse
    /// to encode; once deployed, they encode the `DEPLOYED_*` literals above rather than reads of
    /// `Proposal0027`, so an edit to one of those constants cannot be mirrored here.
    function test_buildL1Actions_UpgradesTheBridgeToTheDeployedImplementation() external {
        if (proposal.placeholdersPending()) {
            vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
            proposal.exposedBuildL1Actions();
            return;
        }

        assertTrue(DEPLOYED_BRIDGE_IMPL_L1 != address(0), "fill in the DEPLOYED_* literals");
        Controller.Action[] memory actions = proposal.exposedBuildL1Actions();
        assertEq(actions.length, 1);
        _assertUpgrades(actions[0], L1.BRIDGE, DEPLOYED_BRIDGE_IMPL_L1);
    }

    function test_buildL2Actions_UpgradesTheBridgeToTheDeployedImplementation() external {
        if (proposal.placeholdersPending()) {
            vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
            proposal.exposedBuildL2Actions();
            return;
        }

        assertTrue(DEPLOYED_BRIDGE_IMPL_L2 != address(0), "fill in the DEPLOYED_* literals");
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            proposal.exposedBuildL2Actions();
        assertEq(executionId, 0);
        assertEq(gasLimit, 5_000_000);
        assertEq(actions.length, 1);
        _assertUpgrades(actions[0], L2.BRIDGE, DEPLOYED_BRIDGE_IMPL_L2);
    }

    /// @dev The DAO executes the L1 action plus one `sendMessage` that `BuildProposal` appends.
    /// Pins the batch `BuildProposal` itself builds and the message it carries, decoded from the
    /// `sendMessage` calldata rather than rebuilt here.
    function test_buildAllActions_AppendsTheL2MessageAfterTheL1Action() external {
        if (proposal.placeholdersPending()) {
            vm.expectRevert(Proposal0027.ImplementationNotDeployed.selector);
            proposal.exposedBuildL1Actions();
            return;
        }

        _assertBatch(
            abi.decode(_productionCalldata(), (Controller.Action[])),
            DEPLOYED_BRIDGE_IMPL_L1,
            DEPLOYED_BRIDGE_IMPL_L2
        );
    }

    /// @dev The fork rehearsal executes the stand-in batch while the constants are placeholders.
    /// It has the proposal's shape now, and once the constants are filled in it must equal what
    /// `BuildProposal` builds byte for byte.
    function test_standInBatch_MatchesTheProposal() external {
        Controller.Action[] memory standIn =
            proposal.standInAllActions(STAND_IN_BRIDGE_IMPL_L1, STAND_IN_BRIDGE_IMPL_L2);
        _assertBatch(standIn, STAND_IN_BRIDGE_IMPL_L1, STAND_IN_BRIDGE_IMPL_L2);
        assertEq(
            abi.encode(proposal.standInL2Message(STAND_IN_BRIDGE_IMPL_L2)),
            abi.encode(proposal.decodeSendMessage(standIn[1].data))
        );

        if (proposal.placeholdersPending()) return;

        // Fed with the proposal's own constants, so this fails on drift between the stand-in and
        // the builders only; the tests above are what check the constants themselves.
        address implL1 = proposal.BRIDGE_NEW_IMPL_L1();
        address implL2 = proposal.BRIDGE_NEW_IMPL_L2();
        bytes memory production = _productionCalldata();
        assertEq(
            abi.encode(proposal.standInAllActions(implL1, implL2)),
            production,
            "the stand-in batch drifted from the proposal"
        );
        Controller.Action[] memory actions = abi.decode(production, (Controller.Action[]));
        assertEq(
            abi.encode(proposal.standInL2Message(implL2)),
            abi.encode(proposal.decodeSendMessage(actions[1].data))
        );
    }

    /// @dev Each constant in `Proposal0027.s.sol` carries a codediff link against the
    /// implementation it replaces, and `Proposal0027.md` repeats both. The links are text, so
    /// nothing else ties them to the constants: this fails when a constant changes and its link,
    /// in either file, still names another `newimpl`.
    function test_codediffLinks_NameTheNewImplementations() external {
        string memory l1Link =
            _codediffLink(OUTGOING_BRIDGE_IMPL_L1, proposal.BRIDGE_NEW_IMPL_L1(), "1");
        string memory l2Link =
            _codediffLink(OUTGOING_BRIDGE_IMPL_L2, proposal.BRIDGE_NEW_IMPL_L2(), "167000");

        string[2] memory paths = [
            "script/layer1/proposals/Proposal0027.s.sol", "script/layer1/proposals/Proposal0027.md"
        ];
        for (uint256 i; i < paths.length; ++i) {
            string memory file = vm.toLowercase(vm.readFile(paths[i]));
            assertTrue(_hasLink(file, l1Link), string.concat(paths[i], ": L1 codediff link"));
            assertTrue(_hasLink(file, l2Link), string.concat(paths[i], ": L2 codediff link"));
        }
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
    /// regenerated after the proposal or `BuildProposal` changed, so a stale file would present
    /// one set of actions for review while the code describes another. This compares the
    /// committed calldata against what `BuildProposal` builds right now, including the bridge
    /// message that wraps the L2 batch. Skipped, not failed, while the constants are placeholders:
    /// the file cannot exist before the implementations do, and the placeholder guard above is
    /// what pins that phase.
    function test_actionFileMatchesTheBuiltCalldata() external {
        if (proposal.placeholdersPending()) {
            vm.skip(true, "Proposal0027 implementations are not deployed yet");
            return;
        }

        assertEq(
            proposal.committedCalldata(),
            _productionCalldata(),
            "Proposal0027.action.md is stale -- regenerate with `P=0027 pnpm proposal`"
        );

        // The generated header names the contract the calldata must be submitted to.
        assertTrue(
            vm.contains(
                vm.readFile("script/layer1/proposals/Proposal0027.action.md"),
                vm.toString(L1.DAO_CONTROLLER)
            ),
            "action file targets the wrong contract"
        );
    }

    /// @dev The calldata `BuildProposal` builds for the DAO controller, read from its production
    /// `l1dryrun` path, which calls `dryrun(abi.encode(_buildAllActions()))` on the DAO controller:
    /// the same bytes `P=0027 pnpm proposal` writes to the action file. A recorder stands in for
    /// the controller, so no copy of the private builder is involved.
    /// @return The ABI-encoded batch.
    function _productionCalldata() internal returns (bytes memory) {
        vm.etch(L1.DAO_CONTROLLER, address(new Proposal0027DryrunRecorder()).code);
        proposal.exposedDryrunL1Actions();
        return Proposal0027DryrunRecorder(L1.DAO_CONTROLLER).batch();
    }

    /// @dev The whole batch: the L1 bridge upgrade, then the `sendMessage` that carries the L2
    /// bridge upgrade to the DelegateController.
    function _assertBatch(
        Controller.Action[] memory _actions,
        address _bridgeImplL1,
        address _bridgeImplL2
    )
        internal
        view
    {
        assertEq(_actions.length, 2);
        _assertUpgrades(_actions[0], L1.BRIDGE, _bridgeImplL1);
        assertEq(_actions[1].target, L1.BRIDGE);
        assertEq(_actions[1].value, 0);

        IBridge.Message memory message = proposal.decodeSendMessage(_actions[1].data);
        assertEq(message.srcOwner, L1.DAO_CONTROLLER);
        assertEq(message.destOwner, L2.PERMISSIONLESS_EXECUTOR);
        assertEq(message.destChainId, 167_000);
        assertEq(message.to, L2.DELEGATE_CONTROLLER);
        assertEq(message.gasLimit, 5_000_000);
        assertEq(message.value, 0);
        assertEq(message.fee, 0);

        Controller.Action[] memory l2Actions = new Controller.Action[](1);
        l2Actions[0] = Controller.Action({
            target: L2.BRIDGE,
            value: 0,
            data: abi.encodeCall(UUPSUpgradeable.upgradeTo, (_bridgeImplL2))
        });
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

    /// @dev Whether `_file` holds `_link` as a whole link: ending its line in the script, or
    /// followed by the padding of its table cell in the runbook. A bare substring match would let
    /// the L1 link, which ends in `chainid=1`, be satisfied by one that ends in `chainid=167000`.
    function _hasLink(string memory _file, string memory _link) internal returns (bool) {
        return vm.contains(_file, string.concat(_link, "\n"))
            || vm.contains(_file, string.concat(_link, " "));
    }

    /// @dev The codediff link for one upgrade, lower-cased so the comparison ignores how the
    /// addresses in the files are checksummed.
    function _codediffLink(
        address _oldImpl,
        address _newImpl,
        string memory _chainId
    )
        internal
        pure
        returns (string memory)
    {
        return vm.toLowercase(
            string.concat(
                "https://codediff.taiko.xyz/?addr=",
                vm.toString(_oldImpl),
                "&newimpl=",
                vm.toString(_newImpl),
                "&chainid=",
                _chainId
            )
        );
    }
}
