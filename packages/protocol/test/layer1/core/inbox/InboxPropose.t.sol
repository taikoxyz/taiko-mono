// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { InboxTestBase } from "./InboxTestBase.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { Inbox } from "src/layer1/core/impl/Inbox.sol";
import { LibBlobs } from "src/layer1/core/libs/LibBlobs.sol";

contract InboxProposeTest is InboxTestBase {
    function test_propose() public {
        _setBlobHashes(1);

        IInbox.ProposeInput memory input = _defaultProposeInput();
        IInbox.CoreState memory expectedState = inbox.getCoreState();

        ProposedEvent memory payload = _proposeAndDecodeWithGas(input, "propose_single");
        uint48 proposalTimestamp = uint48(block.timestamp);
        uint48 originBlockNumber = uint48(block.number - 1);
        bytes32 originBlockHash = blockhash(block.number - 1);

        IInbox.Proposal memory expectedProposal =
            _proposalFromPayload(payload, proposalTimestamp, originBlockNumber, originBlockHash);
        assertEq(payload.id, 1, "proposal id");
        assertEq(payload.proposer, proposer, "proposer");
        assertEq(payload.basefeeSharingPctg, config.basefeeSharingPctg, "basefee sharing");
        assertEq(payload.sources.length, 1, "sources length");
        assertFalse(payload.sources[0].isForcedInclusion, "forced");
        assertEq(payload.sources[0].blobSlice.blobHashes, _getBlobHashes(1), "blob hashes");
        assertEq(payload.sources[0].blobSlice.offset, 0, "blob offset");
        assertEq(payload.sources[0].blobSlice.timestamp, proposalTimestamp, "blob timestamp");

        expectedState.nextProposalId += 1;
        expectedState.lastProposalBlockId = uint48(block.number);
        _assertStateEqual(inbox.getCoreState(), expectedState);
        assertEq(
            inbox.getProposalHash(expectedProposal.id),
            codec.hashProposal(expectedProposal),
            "proposal hash"
        );
    }

    function test_propose_CutoffClosesProposalsButAllowsFinalProof() public {
        assertEq(inbox.proposeCutoff(), 0);
        uint48 cutoff = INITIAL_BLOCK_TIMESTAMP + 1 days;
        inbox.upgradeTo(address(new Inbox(config, cutoff)));
        assertEq(inbox.proposeCutoff(), cutoff);

        vm.warp(cutoff - 1);
        IInbox.ProveInput memory proof = _buildBatchInput(1);
        bytes memory input = codec.encodeProposeInput(_defaultProposeInput());
        for (uint256 i; i < 2; ++i) {
            _advanceBlock();
            vm.expectRevert(Inbox.ProposalsClosed.selector);
            vm.prank(proposer);
            inbox.propose("", input);
        }

        _prove(proof);
        assertEq(inbox.getCoreState().lastFinalizedProposalId, 1);
    }

    function test_propose_RevertWhen_DeadlinePassed() public {
        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.deadline = uint48(block.timestamp - 1);

        bytes memory encodedInput = codec.encodeProposeInput(input);
        vm.expectRevert(Inbox.DeadlineExceeded.selector);
        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_propose_RevertWhen_InsufficientBond() public {
        _setBlobHashes(1);

        vm.startPrank(proposer);
        inbox.requestWithdrawal();
        vm.warp(block.timestamp + config.withdrawalDelay + 1);
        inbox.withdraw(proposer, inbox.getBond(proposer).balance);
        vm.stopPrank();

        IInbox.ProposeInput memory input = _defaultProposeInput();
        bytes memory encodedInput = codec.encodeProposeInput(input);
        vm.expectRevert(Inbox.InsufficientBond.selector);
        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_propose_RevertWhen_WithdrawalRequested() public {
        _setBlobHashes(1);

        vm.prank(proposer);
        inbox.requestWithdrawal();

        IInbox.ProposeInput memory input = _defaultProposeInput();
        bytes memory encodedInput = codec.encodeProposeInput(input);
        vm.expectRevert(Inbox.InsufficientBond.selector);
        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_propose_RevertWhen_SameBlock() public {
        _setBlobHashes(2);
        IInbox.ProposeInput memory input = _defaultProposeInput();
        bytes memory encodedInput = codec.encodeProposeInput(input);

        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);

        vm.prank(proposer);
        vm.expectRevert(Inbox.CannotProposeInCurrentBlock.selector);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_saveForcedInclusion_RevertWhen_NoProposalYet() public {
        _setBlobHashes(1);
        LibBlobs.BlobReference memory forcedRef =
            LibBlobs.BlobReference({ blobStartIndex: 0, numBlobs: 1, offset: 0 });

        uint256 feeInGwei = inbox.getCurrentForcedInclusionFee();
        vm.expectRevert(Inbox.IncorrectProposalCount.selector);
        vm.prank(proposer);
        inbox.saveForcedInclusion{ value: feeInGwei * 1 gwei }(forcedRef);
    }

    function test_propose_RevertWhen_DueForcedInclusionsExceedMaxAndRequestedBelowMax() public {
        _setBlobHashes(13);
        _proposeAndDecode(_defaultProposeInput());

        _advanceBlock();

        for (uint16 i = 1; i <= 12; ++i) {
            _saveForcedInclusion(i);
        }

        vm.warp(block.timestamp + config.forcedInclusionDelay + 1);
        vm.roll(block.number + 1);

        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.numForcedInclusions = 9;

        bytes memory encodedInput = codec.encodeProposeInput(input);
        vm.expectRevert(Inbox.UnprocessedForcedInclusionIsDue.selector);
        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_propose_processesDueForcedInclusionsUpToMaxWhen_MoreAreDue() public {
        _setBlobHashes(13);
        _proposeAndDecode(_defaultProposeInput());

        _advanceBlock();

        for (uint16 i = 1; i <= 12; ++i) {
            _saveForcedInclusion(i);
        }

        vm.warp(block.timestamp + config.forcedInclusionDelay + 1);
        vm.roll(block.number + 1);

        _setBlobHashes(1);

        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.numForcedInclusions = type(uint16).max;

        ProposedEvent memory payload = _proposeAndDecode(input);
        assertEq(payload.sources.length, 11, "sources");

        (uint48 head, uint48 tail) = inbox.getForcedInclusionState();
        assertEq(head, 10, "head");
        assertEq(tail, 12, "tail");
    }

    function test_propose_RevertWhen_ForcedInclusionDueAtExactDelayBoundary() public {
        _setBlobHashes(2);
        _proposeAndDecode(_defaultProposeInput());

        _advanceBlock();

        uint48 inclusionTimestamp = uint48(block.timestamp);

        _saveForcedInclusion(1);

        vm.warp(uint256(inclusionTimestamp) + config.forcedInclusionDelay);
        vm.roll(block.number + 1);

        bytes memory encodedInput = codec.encodeProposeInput(_defaultProposeInput());
        vm.expectRevert(Inbox.UnprocessedForcedInclusionIsDue.selector);
        vm.prank(proposer);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_propose_processesForcedInclusionBeforeDue() public {
        _setBlobHashes(3);
        _proposeAndDecode(_defaultProposeInput());

        _advanceBlock();

        uint48 inclusionTimestamp = uint48(block.timestamp);

        _saveForcedInclusion(1);

        _advanceBlock();

        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.blobReference = LibBlobs.BlobReference({ blobStartIndex: 2, numBlobs: 1, offset: 0 });
        input.numForcedInclusions = 1;

        ProposedEvent memory payload = _proposeAndDecode(input);

        assertEq(payload.sources.length, 2, "sources length");
        assertTrue(payload.sources[0].isForcedInclusion, "forced inclusion");
        assertEq(payload.sources[0].blobSlice.timestamp, inclusionTimestamp, "timestamp");
        assertLt(
            block.timestamp,
            uint256(inclusionTimestamp) + config.forcedInclusionDelay,
            "processed before due"
        );

        (uint48 head, uint48 tail) = inbox.getForcedInclusionState();
        assertEq(head, 1, "head");
        assertEq(tail, 1, "tail");
    }

    function test_propose_RevertWhen_NonProposerEvenIfForcedInclusionTooOld() public {
        // Permissionless proposing remains disabled: even when the oldest forced inclusion is
        // overdue beyond the permissionless multiplier, only authorized proposers may propose.
        _setBlobHashes(3);
        _proposeAndDecode(_defaultProposeInput());
        _advanceBlock();

        _saveForcedInclusion(1);

        uint256 waitTime = uint256(config.forcedInclusionDelay)
            * uint256(config.permissionlessInclusionMultiplier);
        vm.warp(block.timestamp + waitTime + 1);
        vm.roll(block.number + 1);

        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.numForcedInclusions = 1;

        bytes memory encodedInput = codec.encodeProposeInput(input);
        vm.expectRevert();
        vm.prank(David);
        inbox.propose(bytes(""), encodedInput);
    }

    function test_propose_processesForcedInclusion_andRecordsGas() public {
        bytes32[] memory blobHashes = _getBlobHashes(3);
        _setBlobHashes(3);

        ProposedEvent memory first = _proposeAndDecode(_defaultProposeInput());
        _advanceBlock();

        _saveForcedInclusion(1);

        vm.warp(block.timestamp + config.forcedInclusionDelay + 1);
        vm.roll(block.number + 1);

        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.blobReference = LibBlobs.BlobReference({ blobStartIndex: 2, numBlobs: 1, offset: 0 });
        input.numForcedInclusions = 1;

        ProposedEvent memory payload = _proposeAndDecodeWithGas(input, "propose_forced_inclusion");
        uint48 proposalTimestamp = uint48(block.timestamp);
        uint48 originBlockNumber = uint48(block.number - 1);
        bytes32 originBlockHash = blockhash(block.number - 1);
        IInbox.Proposal memory expectedProposal =
            _proposalFromPayload(payload, proposalTimestamp, originBlockNumber, originBlockHash);

        assertEq(payload.sources.length, 2, "sources length");
        assertTrue(payload.sources[0].isForcedInclusion, "forced slot");
        assertEq(payload.sources[0].blobSlice.blobHashes[0], blobHashes[1], "forced blob hash");
        assertEq(payload.sources[1].blobSlice.blobHashes[0], blobHashes[2], "normal blob hash");
        assertEq(payload.id, first.id + 1, "proposal id");
        assertEq(
            inbox.getProposalHash(expectedProposal.id),
            codec.hashProposal(expectedProposal),
            "proposal hash"
        );

        (uint48 head, uint48 tail) = inbox.getForcedInclusionState();
        assertEq(head, 1, "queue head");
        assertEq(tail, 1, "queue tail");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    // =========================================================================
    // Boundary Tests - propose() conditions
    // =========================================================================

    /// @notice Test propose succeeds at exact deadline boundary (block.timestamp == deadline)
    function test_propose_succeedsWhen_DeadlineExact() public {
        _setBlobHashes(1);

        IInbox.ProposeInput memory input = _defaultProposeInput();
        input.deadline = uint48(block.timestamp); // Exact boundary: timestamp == deadline

        // Should succeed because block.timestamp <= deadline
        ProposedEvent memory payload = _proposeAndDecode(input);
        assertEq(payload.id, 1, "should succeed at exact deadline");
    }
}
