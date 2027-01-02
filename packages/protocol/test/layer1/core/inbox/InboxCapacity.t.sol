// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { InboxTestBase } from "./InboxTestBase.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { Inbox } from "src/layer1/core/impl/Inbox.sol";

/// @notice Capacity-focused tests with a small ring buffer to exercise bounds.
contract InboxCapacityTest is InboxTestBase {
    function test_propose_RevertWhen_CapacityExceeded() public {
        _setBlobHashes(3);
        _advanceBlock();
        _proposeAndDecode(_defaultProposeInput());

        _advanceBlock();
        _proposeAndDecode(_defaultProposeInput());

        // Third proposal fills remaining capacity (ringBufferSize=4 -> max unfinalized=3)
        _advanceBlock();
        _proposeAndDecode(_defaultProposeInput());

        _advanceBlock();
        bytes memory encodedInput = codec.encodeProposeInput(_defaultProposeInput());
        vm.expectRevert(Inbox.NotEnoughCapacity.selector);
        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);
    }

    function _buildConfig() internal virtual override returns (IInbox.Config memory) {
        IInbox.Config memory cfg = super._buildConfig();
        cfg.ringBufferSize = 4;
        return cfg;
    }
}

/// @notice Ring buffer tests with larger buffer to test wrap-around behavior.
contract InboxRingBufferTest is InboxTestBase {
    function _buildConfig() internal override returns (IInbox.Config memory cfg) {
        cfg = super._buildConfig();
        // Need headroom for 10-item batches in ring-buffer tests.
        cfg.ringBufferSize = 16;
        return cfg;
    }

    function test_ringBuffer_reuse_after_finalization_recordsGas() public {
        IInbox.ProveInput memory proveInput = _buildBatchInput(2);
        ProposedEvent memory p5;
        for (uint256 i; i < 3; ++i) {
            _advanceBlock();
            p5 = _proposeOne();
        }

        // Prove the first two proposals
        _prove(proveInput);

        _advanceBlock();
        ProposedEvent memory p6 =
            _proposeAndDecodeWithGas(_defaultProposeInput(), "propose_after_ring_buffer_wrap");
        uint48 p6Timestamp = uint48(block.timestamp);
        uint48 p6OriginBlockNumber = uint48(block.number - 1);
        bytes32 p6OriginBlockHash = blockhash(block.number - 1);
        IInbox.Proposal memory expectedP6 =
            _proposalFromPayload(p6, p6Timestamp, p6OriginBlockNumber, p6OriginBlockHash);

        assertEq(p6.id, p5.id + 1, "proposal id");
        assertEq(
            inbox.getProposalHash(expectedP6.id), codec.hashProposal(expectedP6), "proposal hash"
        );
    }
}
