// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030DHarness } from "./Proposal0030DHarness.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0030D } from "script/layer1/proposals/Proposal0030D.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Stands in for the DAO controller and records the batch handed to its `dryrun`.
contract Proposal0030DDryrunRecorder {
    bytes public batch;

    function dryrun(bytes calldata _batch) external {
        batch = _batch;
    }
}

/// @notice Pins Proposal0030D without an RPC: the two bridge upgrades, the message that carries
/// the L2 one, and the placeholder phase. `Proposal0030DFork.t.sol` rehearses it on live state.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030DTest is Test {
    address internal constant STAND_IN_BRIDGE_IMPL_L1 = 0x1010101010101010101010101010101010101010;
    address internal constant STAND_IN_BRIDGE_IMPL_L2 = 0x2020202020202020202020202020202020202020;

    // The same two addresses as the constants in `Proposal0030D.s.sol`, written out as literals
    // rather than read back from `Proposal0030D`, so an edit to a constant there cannot be
    // mirrored here. Fill them in together with the constants.
    // TODO(David C): set both after deployment; see the TODO in `Proposal0030D.s.sol`.
    address internal constant DEPLOYED_BRIDGE_IMPL_L1 = address(0);
    address internal constant DEPLOYED_BRIDGE_IMPL_L2 = address(0);

    // The implementations Proposal0027 installs, which this proposal replaces: the `addr` of the
    // codediff links.
    address internal constant OUTGOING_BRIDGE_IMPL_L1 = 0x56438dC221456De95fBFAe0161AADF0384690882;
    address internal constant OUTGOING_BRIDGE_IMPL_L2 = 0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64;

    Proposal0030DHarness internal proposal;

    function setUp() external {
        proposal = new Proposal0030DHarness();
    }

    /// @dev While the constants in `Proposal0030D.s.sol` are placeholders the builders must refuse
    /// to encode; once deployed, they encode the `DEPLOYED_*` literals above.
    function test_buildL1Actions_UpgradesTheBridgeToTheDeployedImplementation() external {
        if (proposal.placeholdersPending()) {
            vm.expectRevert(Proposal0030D.ImplementationNotDeployed.selector);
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
            vm.expectRevert(Proposal0030D.ImplementationNotDeployed.selector);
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
    function test_buildAllActions_AppendsTheL2MessageAfterTheL1Action() external {
        if (proposal.placeholdersPending()) {
            vm.expectRevert(Proposal0030D.ImplementationNotDeployed.selector);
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

    /// @dev Both bridges need the vault-lock check, and a recall needs both, so a batch that
    /// upgrades one chain while the other leg still reverts cannot be built by accident.
    function test_placeholders_AreFilledInTogether() external view {
        assertEq(
            proposal.BRIDGE_NEW_IMPL_L1() == address(0),
            proposal.BRIDGE_NEW_IMPL_L2() == address(0),
            "fill in both Proposal0030D constants"
        );
        assertEq(DEPLOYED_BRIDGE_IMPL_L1, proposal.BRIDGE_NEW_IMPL_L1(), "DEPLOYED_* literal");
        assertEq(DEPLOYED_BRIDGE_IMPL_L2, proposal.BRIDGE_NEW_IMPL_L2(), "DEPLOYED_* literal");
    }

    /// @dev Once deployed, each constant in `Proposal0030D.s.sol` carries a codediff link against
    /// the implementation Proposal0027 installs, and `Proposal0030.md` repeats both. Skipped while
    /// the constants are placeholders, since the links are added with them.
    function test_codediffLinks_NameTheNewImplementations() external {
        if (proposal.placeholdersPending()) {
            vm.skip(true, "Proposal0030D implementations are not deployed yet");
            return;
        }

        string memory l1Link =
            _codediffLink(OUTGOING_BRIDGE_IMPL_L1, proposal.BRIDGE_NEW_IMPL_L1(), "1");
        string memory l2Link =
            _codediffLink(OUTGOING_BRIDGE_IMPL_L2, proposal.BRIDGE_NEW_IMPL_L2(), "167000");

        string[2] memory paths = [
            "script/layer1/proposals/Proposal0030D.s.sol", "script/layer1/proposals/Proposal0030.md"
        ];
        for (uint256 i; i < paths.length; ++i) {
            string memory file = vm.toLowercase(vm.readFile(paths[i]));
            assertTrue(_hasLink(file, l1Link), string.concat(paths[i], ": L1 codediff link"));
            assertTrue(_hasLink(file, l2Link), string.concat(paths[i], ": L2 codediff link"));
        }
    }

    /// @dev `Proposal0030D.action.md` is the payload the DAO executes, generated out of band by
    /// `P=0030D pnpm proposal`. This compares the committed calldata against what `BuildProposal`
    /// builds right now. Skipped while the constants are placeholders: the file cannot exist
    /// before the implementations do.
    function test_actionFile_MatchesTheBuiltCalldata() external {
        if (proposal.placeholdersPending()) {
            vm.skip(true, "Proposal0030D implementations are not deployed yet");
            return;
        }

        assertEq(
            proposal.committedCalldata(),
            _productionCalldata(),
            "Proposal0030D.action.md is stale -- regenerate with `P=0030D pnpm proposal`"
        );
        assertTrue(
            vm.contains(
                vm.readFile("script/layer1/proposals/Proposal0030D.action.md"),
                vm.toString(L1.DAO_CONTROLLER)
            ),
            "action file targets the wrong contract"
        );
    }

    /// @dev The calldata `BuildProposal` builds for the DAO controller, read from its production
    /// `l1dryrun` path with a recorder standing in for the controller.
    /// @return The ABI-encoded batch.
    function _productionCalldata() internal returns (bytes memory) {
        vm.etch(L1.DAO_CONTROLLER, address(new Proposal0030DDryrunRecorder()).code);
        proposal.exposedDryrunL1Actions();
        return Proposal0030DDryrunRecorder(L1.DAO_CONTROLLER).batch();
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

        // The relayer invocation budget pinned in `Proposal0030DFork.t.sol` is derived from this
        // size. Re-derive both together when the action list changes.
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

    /// @dev Whether `_file` holds `_link` as a whole link, so that the L1 link, which ends in
    /// `chainid=1`, is not satisfied by one that ends in `chainid=167000`.
    function _hasLink(string memory _file, string memory _link) internal returns (bool) {
        return vm.contains(_file, string.concat(_link, "\n"))
            || vm.contains(_file, string.concat(_link, " "));
    }

    /// @dev The codediff link for one upgrade, lower-cased.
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
