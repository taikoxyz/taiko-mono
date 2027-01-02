// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { InboxTestBase } from "./InboxTestBase.sol";
import { IBondManager } from "src/layer1/core/iface/IBondManager.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { Inbox } from "src/layer1/core/impl/Inbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

contract InboxProveTest is InboxTestBase {
    // ---------------------------------------------------------------------
    // Happy paths
    // ---------------------------------------------------------------------
    function test_prove_single() public {
        _proveBatchAndRecordGas(1, "prove_single");
    }

    function test_prove_batch2() public {
        _proveBatchAndRecordGas(2, "prove_batch_2");
    }

    function test_prove_batch3() public {
        _proveBatchAndRecordGas(3, "prove_batch_3");
    }

    function test_prove_batch5() public {
        _proveBatchAndRecordGas(5, "prove_batch_5");
    }

    function test_prove_batch10() public {
        _proveBatchAndRecordGas(10, "prove_batch_10");
    }

    // ---------------------------------------------------------------------
    // Proof verifier args
    // ---------------------------------------------------------------------
    function test_prove_passesProposalAge_forSingleProposalProofs() public {
        IInbox.ProveInput memory input = _buildBatchInput(1);

        vm.warp(uint256(input.commitment.transitions[0].timestamp) + 123);

        bytes32 expectedCommitmentHash = codec.hashCommitment(input.commitment);

        vm.expectCall(
            address(verifier),
            abi.encodeCall(
                IProofVerifier.verifyProof, (123, expectedCommitmentHash, bytes("proof"))
            )
        );
        _prove(input);
    }

    function test_prove_passesZeroProposalAge_forMultiProposalBatches() public {
        IInbox.ProveInput memory input = _buildBatchInput(2);

        bytes32 expectedCommitmentHash = codec.hashCommitment(input.commitment);

        vm.expectCall(
            address(verifier),
            abi.encodeCall(IProofVerifier.verifyProof, (0, expectedCommitmentHash, bytes("proof")))
        );
        _prove(input);
    }

    // ---------------------------------------------------------------------
    // Bounds and validation
    // ---------------------------------------------------------------------
    function test_prove_RevertWhen_EmptyBatch() public {
        IInbox.ProveInput memory emptyInput = _buildInput(
            1, inbox.getCoreState().lastFinalizedBlockHash, new IInbox.Transition[](0), bytes32(0)
        );

        _expectProveRevert(emptyInput, Inbox.EmptyBatch.selector);
    }

    function test_prove_RevertWhen_FirstProposalIdTooLarge() public {
        IInbox.ProveInput memory input = _buildBatchInput(1);
        ++input.commitment.firstProposalId;

        _expectProveRevert(input, Inbox.FirstProposalIdTooLarge.selector);
    }

    function test_prove_RevertWhen_LastProposalIdTooLarge() public {
        ProposedEvent memory payload = _proposeOne();
        uint48 proposalTimestamp = uint48(block.timestamp);

        IInbox.Transition[] memory transitions = new IInbox.Transition[](2);
        transitions[0] = _transitionFor(payload, proposalTimestamp, keccak256("checkpoint1"));
        transitions[1] = _transitionFor(payload, proposalTimestamp, keccak256("checkpoint2"));

        IInbox.ProveInput memory input = _buildInputWithCheckpoint(
            payload.id,
            inbox.getCoreState().lastFinalizedBlockHash,
            transitions,
            uint48(block.number),
            keccak256("stateRoot")
        );

        _expectProveRevert(input, Inbox.LastProposalIdTooLarge.selector);
    }

    function test_prove_RevertWhen_ParentBlockHashMismatch() public {
        ProposedEvent memory p1 = _proposeOne();
        uint48 p1Timestamp = uint48(block.timestamp);
        _advanceBlock();
        ProposedEvent memory p2 = _proposeOne();
        uint48 p2Timestamp = uint48(block.timestamp);

        IInbox.Transition[] memory transitions = new IInbox.Transition[](2);
        transitions[0] = _transitionFor(p1, p1Timestamp, keccak256("checkpoint1"));
        transitions[1] = _transitionFor(p2, p2Timestamp, keccak256("checkpoint2"));

        IInbox.ProveInput memory input =
            _buildInput(1, bytes32(uint256(999)), transitions, keccak256("stateRoot"));

        _expectProveRevert(input, Inbox.ParentBlockHashMismatch.selector);
    }

    function test_prove_acceptsProofWithFinalizedPrefix() public {
        ProposedEvent memory p1 = _proposeOne();
        uint48 p1Timestamp = uint48(block.timestamp);
        _advanceBlock();
        ProposedEvent memory p2 = _proposeOne();
        uint48 p2Timestamp = uint48(block.timestamp);
        _advanceBlock();
        ProposedEvent memory p3 = _proposeOne();
        uint48 p3Timestamp = uint48(block.timestamp);

        bytes32 p1Checkpoint = keccak256("checkpoint1");
        {
            IInbox.Transition[] memory firstBatch =
                _transitionArrayFor(p1, p1Timestamp, p1Checkpoint);
            uint48 endBlockNumber1 = uint48(block.number + 123);
            bytes32 endStateRoot1 = keccak256("stateRoot1");
            IInbox.ProveInput memory firstInput = _buildInputWithCheckpoint(
                p1.id,
                inbox.getCoreState().lastFinalizedBlockHash,
                firstBatch,
                endBlockNumber1,
                endStateRoot1
            );
            _prove(firstInput);

            assertEq(inbox.getCoreState().lastFinalizedProposalId, p1.id, "p1 finalized");

            ICheckpointStore.Checkpoint memory checkpoint1 =
                signalService.getCheckpoint(endBlockNumber1);
            assertEq(checkpoint1.blockHash, p1Checkpoint, "checkpoint1 blockHash");
            assertEq(checkpoint1.stateRoot, endStateRoot1, "checkpoint1 stateRoot");
        }

        vm.warp(block.timestamp + 1);

        IInbox.Transition[] memory fullBatch = new IInbox.Transition[](3);
        fullBatch[0] = _transitionFor(p1, p1Timestamp, p1Checkpoint);
        fullBatch[1] = _transitionFor(p2, p2Timestamp, keccak256("checkpoint2"));
        fullBatch[2] = _transitionFor(p3, p3Timestamp, keccak256("checkpoint3"));

        uint48 endBlockNumber2 = uint48(block.number + 456);
        IInbox.ProveInput memory fullInput = _buildInputWithCheckpoint(
            p1.id, bytes32(0), fullBatch, endBlockNumber2, keccak256("stateRoot3")
        );
        _prove(fullInput);

        IInbox.CoreState memory state = inbox.getCoreState();
        assertEq(state.lastFinalizedProposalId, p3.id, "finalized id");
        assertEq(state.lastFinalizedBlockHash, fullBatch[2].blockHash, "checkpoint hash");
        assertEq(state.lastCheckpointTimestamp, uint48(block.timestamp), "checkpoint timestamp");

        ICheckpointStore.Checkpoint memory checkpoint2 =
            signalService.getCheckpoint(endBlockNumber2);
        assertEq(checkpoint2.blockHash, fullBatch[2].blockHash, "checkpoint2 blockHash");
        assertEq(checkpoint2.stateRoot, keccak256("stateRoot3"), "checkpoint2 stateRoot");
    }

    function test_prove_RevertWhen_FinalizedPrefixHashMismatch() public {
        ProposedEvent memory p1 = _proposeOne();
        uint48 p1Timestamp = uint48(block.timestamp);
        _advanceBlock();
        ProposedEvent memory p2 = _proposeOne();
        uint48 p2Timestamp = uint48(block.timestamp);

        bytes32 p1Checkpoint = keccak256("checkpoint1");
        IInbox.Transition[] memory firstBatch = _transitionArrayFor(p1, p1Timestamp, p1Checkpoint);

        IInbox.ProveInput memory firstInput = _buildInput(
            p1.id, inbox.getCoreState().lastFinalizedBlockHash, firstBatch, keccak256("stateRoot1")
        );
        _prove(firstInput);

        IInbox.Transition[] memory fullBatch = new IInbox.Transition[](2);
        fullBatch[0] = _transitionFor(p1, p1Timestamp, keccak256("wrongCheckpoint"));
        fullBatch[1] = _transitionFor(p2, p2Timestamp, keccak256("checkpoint2"));

        IInbox.ProveInput memory fullInput =
            _buildInput(p1.id, bytes32(0), fullBatch, keccak256("stateRoot2"));

        _expectProveRevert(fullInput, Inbox.ParentBlockHashMismatch.selector);
    }

    // ---------------------------------------------------------------------
    // Bond processing
    // ---------------------------------------------------------------------
    function test_prove_processesBond_whenLate() public {
        ProposedEvent memory p1 = _proposeOne();
        uint48 p1Timestamp = uint48(block.timestamp);
        _advanceBlock();
        ProposedEvent memory p2 = _proposeOne();
        uint48 p2Timestamp = uint48(block.timestamp);

        vm.warp(block.timestamp + config.provingWindow + 1);

        IInbox.Transition[] memory transitions = new IInbox.Transition[](2);
        transitions[0] = IInbox.Transition({
            proposer: p1.proposer, timestamp: p1Timestamp, blockHash: keccak256("checkpoint1")
        });
        transitions[1] = _transitionFor(p2, p2Timestamp, keccak256("checkpoint2"));

        IInbox.ProveInput memory input = _buildInput(
            p1.id, inbox.getCoreState().lastFinalizedBlockHash, transitions, keccak256("stateRoot")
        );

        uint64 proposerBalanceBefore = inbox.getBond(proposer).balance;
        uint64 proverBalanceBefore = inbox.getBond(prover).balance;

        uint64 debited = config.livenessBond;
        uint64 payeeAmount = debited / 2;
        uint64 amountToSlash = debited - payeeAmount;

        vm.expectEmit();
        emit IBondManager.LivenessBondSettled(
            proposer, prover, config.livenessBond, payeeAmount, amountToSlash
        );

        _prove(input);

        assertEq(
            uint256(inbox.getBond(proposer).balance),
            uint256(proposerBalanceBefore - debited),
            "payer debited"
        );
        assertEq(
            uint256(inbox.getBond(prover).balance),
            uint256(proverBalanceBefore + payeeAmount),
            "payee credited"
        );
    }

    function test_prove_processesBond_whenPayerEqualsPayee() public {
        IInbox.ProveInput memory input = _buildBatchInput(1);
        input.commitment.actualProver = proposer;
        vm.warp(block.timestamp + config.provingWindow + 1);

        uint64 proposerBalanceBefore = inbox.getBond(proposer).balance;
        bytes memory encodedInput = codec.encodeProveInput(input);
        vm.prank(proposer);
        inbox.prove(encodedInput, bytes("proof"));

        uint64 debited = config.livenessBond;
        uint64 payeeAmount = debited / 2;
        uint64 expectedBalance = proposerBalanceBefore - debited + payeeAmount;

        assertEq(
            uint256(inbox.getBond(proposer).balance),
            uint256(expectedBalance),
            "payer==payee bond split"
        );
    }

    function test_prove_processesBond_whenLate_withPartialBond() public {
        uint64 payerBond = (config.livenessBond / 2) + 1;
        address payer = proposer;

        IInbox.ProveInput memory input = _buildBatchInput(1);
        _reduceBondTo(payer, payerBond); // Also warps past the proving window

        uint64 payerBalanceBefore = inbox.getBond(payer).balance;
        uint64 proverBalanceBefore = inbox.getBond(prover).balance;
        uint64 payeeAmount = payerBalanceBefore / 2;
        uint64 slashedAmount = payerBalanceBefore - payeeAmount;

        vm.expectEmit();
        emit IBondManager.LivenessBondSettled(
            payer, prover, config.livenessBond, payeeAmount, slashedAmount
        );

        _prove(input);

        assertEq(uint256(inbox.getBond(payer).balance), 0, "payer debited");
        assertEq(
            uint256(inbox.getBond(prover).balance),
            uint256(proverBalanceBefore + payeeAmount),
            "payee credited"
        );
    }

    // ---------------------------------------------------------------------
    // Boundary Tests - Bond timing
    // ---------------------------------------------------------------------
    function test_prove_noBondChange_atExactProvingWindowBoundary() public {
        IInbox.ProveInput memory input = _buildBatchInput(1);
        vm.warp(block.timestamp + config.provingWindow);

        uint64 proposerBalanceBefore = inbox.getBond(proposer).balance;
        uint64 proverBalanceBefore = inbox.getBond(prover).balance;
        _prove(input);

        assertEq(
            uint256(inbox.getBond(proposer).balance),
            uint256(proposerBalanceBefore),
            "payer unchanged at boundary"
        );
        assertEq(
            uint256(inbox.getBond(prover).balance),
            uint256(proverBalanceBefore),
            "payee unchanged at boundary"
        );
    }

    // ---------------------------------------------------------------------
    // Checkpoint syncing (prove always saves a checkpoint)
    // ---------------------------------------------------------------------
    function test_prove_RevertWhen_CheckpointBlockHashOrStateRootZero() public {
        ProposedEvent memory payload = _proposeOne();
        bytes32[2] memory blockHashes = [bytes32(0), keccak256("blockHash")];
        bytes32[2] memory stateRoots = [keccak256("stateRoot"), bytes32(0)];

        for (uint256 i; i < blockHashes.length; ++i) {
            IInbox.ProveInput memory input = _buildInputWithCheckpoint(
                payload.id,
                inbox.getCoreState().lastFinalizedBlockHash,
                _transitionArrayFor(payload, uint48(block.timestamp), blockHashes[i]),
                uint48(block.number),
                stateRoots[i]
            );

            _expectProveRevert(input, SignalService.SS_INVALID_CHECKPOINT.selector);
        }
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------
    function _proveBatchAndRecordGas(uint256 _count, string memory _benchName) private {
        IInbox.ProveInput memory input = _buildBatchInput(_count);

        _proveWithGas(input, _benchName);

        IInbox.CoreState memory state = inbox.getCoreState();
        assertEq(
            state.lastFinalizedProposalId,
            input.commitment.firstProposalId + _count - 1,
            "finalized id"
        );
        assertEq(
            state.lastFinalizedBlockHash,
            input.commitment.transitions[_count - 1].blockHash,
            "checkpoint hash"
        );
    }

    function _reduceBondTo(address _account, uint64 _targetBalance) internal {
        uint64 balance = inbox.getBond(_account).balance;
        require(balance >= _targetBalance, "target balance too high");

        vm.startPrank(_account);
        inbox.requestWithdrawal();
        vm.stopPrank();

        vm.warp(block.timestamp + config.withdrawalDelay + 1);

        vm.startPrank(_account);
        inbox.withdraw(_account, balance - _targetBalance);
        vm.stopPrank();
    }

    function _buildInput(
        uint48 _firstProposalId,
        bytes32 _parentBlockHash,
        IInbox.Transition[] memory _transitions,
        bytes32 _endStateRoot
    )
        internal
        view
        returns (IInbox.ProveInput memory)
    {
        return _buildInputWithCheckpoint(
            _firstProposalId, _parentBlockHash, _transitions, uint48(block.number), _endStateRoot
        );
    }

    function _buildInputWithCheckpoint(
        uint48 _firstProposalId,
        bytes32 _parentBlockHash,
        IInbox.Transition[] memory _transitions,
        uint48 _endBlockNumber,
        bytes32 _endStateRoot
    )
        internal
        view
        returns (IInbox.ProveInput memory)
    {
        uint256 lastProposalId = _firstProposalId + _transitions.length - 1;
        return IInbox.ProveInput({
            commitment: IInbox.Commitment({
                firstProposalId: _firstProposalId,
                firstProposalParentBlockHash: _parentBlockHash,
                lastProposalHash: inbox.getProposalHash(lastProposalId),
                actualProver: prover,
                endBlockNumber: _endBlockNumber,
                endStateRoot: _endStateRoot,
                transitions: _transitions
            })
        });
    }

    function _transitionArrayFor(
        ProposedEvent memory _payload,
        uint48 _proposalTimestamp,
        bytes32 _blockHash
    )
        internal
        pure
        returns (IInbox.Transition[] memory transitions_)
    {
        transitions_ = new IInbox.Transition[](1);
        transitions_[0] = _transitionFor(_payload, _proposalTimestamp, _blockHash);
    }
}
