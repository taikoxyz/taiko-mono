// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030D } from "script/layer1/proposals/Proposal0030D.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Exposes Proposal0030D's builders to `Proposal0030D.t.sol` and `Proposal0030DFork.t.sol`.
///
/// The batch the DAO executes is built by `BuildProposal._buildAllActions`, which is private.
/// The tests read it through the production `l1dryrun` path (`exposedDryrunL1Actions`) and the
/// committed `Proposal0030D.action.md` (`committedCalldata`), so no copy of that builder is
/// trusted.
///
/// The proposal encodes its two constants directly, so while they are placeholders its builders
/// revert and cannot be rehearsed. The `standIn*` functions build the same batch against
/// injectable addresses for that phase. They restate the proposal's two parameters and the
/// wrapping, and `test_standInBatch_MatchesTheProposal` compares them with the production batch
/// byte for byte once the constants are filled in.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030DHarness is Proposal0030D {
    /// @dev The values `Proposal0030D.buildL2Actions` returns, restated for the stand-in batch.
    uint64 private constant _STAND_IN_L2_EXECUTION_ID = 0;
    uint32 private constant _STAND_IN_L2_GAS_LIMIT = 5_000_000;

    /// @dev The generated file the DAO's calldata is taken from.
    string private constant _ACTION_FILE = "script/layer1/proposals/Proposal0030D.action.md";

    error ActionFileWithoutSingleCalldataLine();
    error NotSendMessage();

    /// @dev Runs the production `l1dryrun` path, which calls the DAO controller's `dryrun` with
    /// `abi.encode(BuildProposal._buildAllActions())`: exactly what `P=0030D pnpm proposal`
    /// writes to the action file.
    function exposedDryrunL1Actions() external {
        dryrunL1Actions();
    }

    /// @dev The calldata committed in `Proposal0030D.action.md`. Split on the label rather than
    /// on backtick position: the file is prettier-formatted by the pre-commit hook, so line breaks
    /// are not stable but the label is.
    /// @return calldata_ The ABI-encoded batch the DAO controller executes.
    function committedCalldata() public view returns (bytes memory calldata_) {
        string[] memory afterLabel = vm.split(vm.readFile(_ACTION_FILE), "- Calldata: `");
        require(afterLabel.length == 2, ActionFileWithoutSingleCalldataLine());
        calldata_ = vm.parseBytes(vm.split(afterLabel[1], "`")[0]);
    }

    /// @dev The batch committed in `Proposal0030D.action.md`, decoded.
    /// @return The actions the DAO controller executes.
    function committedAllActions() external view returns (Controller.Action[] memory) {
        return abi.decode(committedCalldata(), (Controller.Action[]));
    }

    /// @dev The batch the proposal would build if its constants were `_bridgeImplL1` and
    /// `_bridgeImplL2`, for rehearsals that run while they are placeholders.
    /// @param _bridgeImplL1 The implementation the L1 bridge proxy upgrades to.
    /// @param _bridgeImplL2 The implementation the L2 bridge proxy upgrades to.
    /// @return The stand-in batch.
    function standInAllActions(
        address _bridgeImplL1,
        address _bridgeImplL2
    )
        external
        pure
        returns (Controller.Action[] memory)
    {
        Controller.Action[] memory l1Actions = new Controller.Action[](1);
        l1Actions[0] = buildUpgradeAction(L1.BRIDGE, _bridgeImplL1);
        return _allActions(l1Actions, _standInL2Message(_bridgeImplL2));
    }

    /// @dev The message the last action of `standInAllActions` sends.
    /// @param _bridgeImplL2 The implementation the L2 bridge proxy upgrades to.
    /// @return The stand-in message.
    function standInL2Message(address _bridgeImplL2)
        external
        pure
        returns (IBridge.Message memory)
    {
        return _standInL2Message(_bridgeImplL2);
    }

    /// @dev Decodes the message a `sendMessage` action carries.
    /// @param _data The action's calldata.
    /// @return The message.
    function decodeSendMessage(bytes calldata _data)
        external
        pure
        returns (IBridge.Message memory)
    {
        if (bytes4(_data[:4]) != IBridge.sendMessage.selector) {
            revert NotSendMessage();
        }
        return abi.decode(_data[4:], (IBridge.Message));
    }

    function exposedBuildL1Actions() external pure returns (Controller.Action[] memory) {
        return buildL1Actions();
    }

    function exposedBuildL2Actions()
        external
        pure
        returns (uint64, uint32, Controller.Action[] memory)
    {
        return buildL2Actions();
    }

    /// @return True while either implementation constant of the proposal is still zero.
    function placeholdersPending() external pure returns (bool) {
        return BRIDGE_NEW_IMPL_L1 == address(0) || BRIDGE_NEW_IMPL_L2 == address(0);
    }

    /// @dev The L2 message for a stand-in implementation.
    /// @param _bridgeImplL2 The implementation the L2 bridge proxy upgrades to.
    /// @return The message.
    function _standInL2Message(address _bridgeImplL2)
        private
        pure
        returns (IBridge.Message memory)
    {
        Controller.Action[] memory l2Actions = new Controller.Action[](1);
        l2Actions[0] = buildUpgradeAction(L2.BRIDGE, _bridgeImplL2);
        return _l2Message(_STAND_IN_L2_EXECUTION_ID, _STAND_IN_L2_GAS_LIMIT, l2Actions);
    }

    /// @dev Restates the message `BuildProposal._buildAllActions` wraps the L2 batch into.
    /// @param _l2ExecutionId The DelegateController execution id.
    /// @param _l2GasLimit The gas limit the message carries.
    /// @param _l2Actions The L2 batch.
    /// @return message_ The message, as `sendMessage` receives it.
    function _l2Message(
        uint64 _l2ExecutionId,
        uint32 _l2GasLimit,
        Controller.Action[] memory _l2Actions
    )
        private
        pure
        returns (IBridge.Message memory message_)
    {
        message_.srcOwner = L1.DAO_CONTROLLER;
        message_.destOwner = L2.PERMISSIONLESS_EXECUTOR;
        message_.destChainId = 167_000;
        message_.gasLimit = _l2GasLimit;
        message_.to = L2.DELEGATE_CONTROLLER;
        message_.data = abi.encodeCall(
            IMessageInvocable.onMessageInvocation,
            (abi.encodePacked(_l2ExecutionId, abi.encode(_l2Actions)))
        );
    }

    /// @dev Restates `BuildProposal._buildAllActions` for a proposal with an L2 leg.
    /// @param _l1Actions The L1 actions.
    /// @param _message The bridge message carrying the L2 batch.
    /// @return actions_ The L1 actions plus the `sendMessage` for `_message`.
    function _allActions(
        Controller.Action[] memory _l1Actions,
        IBridge.Message memory _message
    )
        private
        pure
        returns (Controller.Action[] memory actions_)
    {
        actions_ = new Controller.Action[](_l1Actions.length + 1);
        for (uint256 i; i < _l1Actions.length; ++i) {
            actions_[i] = _l1Actions[i];
        }
        actions_[_l1Actions.length] = Controller.Action({
            target: L1.BRIDGE, value: 0, data: abi.encodeCall(IBridge.sendMessage, (_message))
        });
    }
}
