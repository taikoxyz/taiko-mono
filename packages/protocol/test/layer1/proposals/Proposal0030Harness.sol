// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030A } from "script/layer1/proposals/Proposal0030A.s.sol";
import { Proposal0030B } from "script/layer1/proposals/Proposal0030B.s.sol";
import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import { Proposal0030C } from "script/layer1/proposals/Proposal0030C.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Exposes a Proposal0030 part's builders to `Proposal0030.t.sol` and
/// `Proposal0030Fork.t.sol`: against injectable forwarders, and as production builds them from
/// the `BRIDGED_*_FORWARDER_*` constants.
/// @custom:security-contact security@taiko.xyz
abstract contract Proposal0030HarnessBase is Proposal0030Base {
    /// @notice This part's L1 actions.
    function exposedBuildL1Actions(Forwarders memory _l1)
        external
        pure
        returns (Controller.Action[] memory)
    {
        return buildL1Actions(_l1);
    }

    /// @notice This part's L1 actions as `P=0030x pnpm proposal` builds them, from the Ethereum
    /// forwarder constants. Reverts while one of them is a placeholder and the part has L1
    /// actions.
    function exposedBuildL1Actions() external pure returns (Controller.Action[] memory) {
        return buildL1Actions();
    }

    /// @notice This part's L2 leg.
    function exposedBuildL2Actions(Forwarders memory _l2)
        external
        pure
        returns (uint64, uint32, Controller.Action[] memory)
    {
        return buildL2Actions(_l2);
    }

    /// @notice This part's L2 leg as `P=0030x pnpm proposal` builds it, from the Taiko forwarder
    /// constants. Reverts while one of them is a placeholder.
    function exposedBuildL2Actions()
        external
        pure
        returns (uint64, uint32, Controller.Action[] memory)
    {
        return buildL2Actions();
    }

    /// @notice The Ethereum forwarders recorded in `Proposal0030Base`; zero while not deployed.
    function exposedL1Forwarders() external pure returns (Forwarders memory) {
        return _l1Forwarders();
    }

    /// @notice The Taiko forwarders recorded in `Proposal0030Base`; zero while not deployed.
    function exposedL2Forwarders() external pure returns (Forwarders memory) {
        return _l2Forwarders();
    }

    /// @notice The message the part's `sendMessage` action carries, as `sendMessage` receives
    /// it. Empty for a part without an L2 leg.
    function exposedBuildL2Message(Forwarders memory _l2)
        external
        pure
        returns (IBridge.Message memory)
    {
        return _l2Message(_l2);
    }

    /// @notice What `BuildProposal._buildAllActions` builds and `P=0030x pnpm proposal` writes to
    /// the action file: the L1 actions followed by one `sendMessage` carrying the L2 batch.
    /// `_buildAllActions` is private to `BuildProposal`, so the wrapping is reproduced here
    /// verbatim. `Proposal0030.t.sol` compares a committed action file against this.
    function exposedBuildAllActions(
        Forwarders memory _l1,
        Forwarders memory _l2
    )
        external
        pure
        returns (Controller.Action[] memory)
    {
        return _allActions(_l1, _l2);
    }

    /// @notice The calldata of the one action the Aragon proposal carries: `execute` on the DAO
    /// controller. Its length is what the Standard Multisig and the optimistic plugin each store.
    function exposedDaoActionData(
        Forwarders memory _l1,
        Forwarders memory _l2
    )
        external
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(MainnetDAOController.execute, (abi.encode(_allActions(_l1, _l2))));
    }

    /// @dev Mirrors `BuildProposal._buildAllActions`.
    function _allActions(
        Forwarders memory _l1,
        Forwarders memory _l2
    )
        private
        pure
        returns (Controller.Action[] memory all_)
    {
        Controller.Action[] memory l1Actions = buildL1Actions(_l1);
        (,, Controller.Action[] memory l2Actions) = buildL2Actions(_l2);
        all_ = new Controller.Action[](l1Actions.length + (l2Actions.length > 0 ? 1 : 0));
        for (uint256 i; i < l1Actions.length; ++i) {
            all_[i] = l1Actions[i];
        }
        if (l2Actions.length > 0) {
            all_[l1Actions.length] = Controller.Action({
                target: L1.BRIDGE,
                value: 0,
                data: abi.encodeCall(IBridge.sendMessage, (_l2Message(_l2)))
            });
        }
    }

    /// @dev Mirrors the message `BuildProposal._buildAllActions` wraps the L2 batch into.
    function _l2Message(Forwarders memory _l2)
        private
        pure
        returns (IBridge.Message memory message_)
    {
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory l2Actions) =
            buildL2Actions(_l2);
        if (l2Actions.length == 0) return message_;
        message_.srcOwner = L1.DAO_CONTROLLER;
        message_.destOwner = L2.PERMISSIONLESS_EXECUTOR;
        message_.destChainId = 167_000;
        message_.gasLimit = gasLimit;
        message_.to = L2.DELEGATE_CONTROLLER;
        message_.data = abi.encodeCall(
            IMessageInvocable.onMessageInvocation,
            (abi.encodePacked(executionId, abi.encode(l2Actions)))
        );
    }
}

/// @custom:security-contact security@taiko.xyz
contract Proposal0030AHarness is Proposal0030A, Proposal0030HarnessBase { }

/// @custom:security-contact security@taiko.xyz
contract Proposal0030BHarness is Proposal0030B, Proposal0030HarnessBase { }

/// @custom:security-contact security@taiko.xyz
contract Proposal0030CHarness is Proposal0030C, Proposal0030HarnessBase { }
