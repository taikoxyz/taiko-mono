// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { InboxTestBase } from "./InboxTestBase.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { Inbox } from "src/layer1/core/impl/Inbox.sol";

contract InboxWhitelistProverTest is InboxTestBase {
    address internal whitelistedProver = address(0x1234);

    function setUp() public override {
        super.setUp();
        proverWhitelistContract.whitelistProver(whitelistedProver, true);
    }

    // ---------------------------------------------------------------
    // Tests (public - state-changing)
    // ---------------------------------------------------------------

    function test_prove_skipsBondInstruction_whenCallerIsWhitelistedProver() public {
        prover = whitelistedProver;
        IInbox.ProveInput memory input = _buildBatchInput(1);

        // Warp past proving window to ensure bond would normally be emitted
        vm.warp(block.timestamp + config.provingWindow + 1);

        uint64 proposerBalanceBefore = inbox.getBond(proposer).balance;
        uint64 whitelistedBalanceBefore = inbox.getBond(whitelistedProver).balance;

        _prove(input);

        assertEq(
            inbox.getCoreState().lastFinalizedProposalId,
            input.commitment.firstProposalId,
            "finalized id"
        );
        assertEq(
            uint256(inbox.getBond(proposer).balance),
            uint256(proposerBalanceBefore),
            "no bond change for proposer"
        );
        assertEq(
            uint256(inbox.getBond(whitelistedProver).balance),
            uint256(whitelistedBalanceBefore),
            "no bond change for whitelisted prover"
        );
    }

    /// @dev However old the proposal is: fresh, past the proving window, or past the permissionless
    /// proving delay.
    function test_prove_RevertWhen_CallerIsNotWhitelistedProver() public {
        IInbox.ProveInput memory input = _buildBatchInput(1);
        uint256 proposedAt = input.commitment.transitions[0].timestamp;
        _expectProveRevert(input, Inbox.ProverNotWhitelisted.selector);

        vm.warp(proposedAt + config.provingWindow + 1);
        _expectProveRevert(input, Inbox.ProverNotWhitelisted.selector);

        vm.warp(proposedAt + config.permissionlessProvingDelay + 1);
        _expectProveRevert(input, Inbox.ProverNotWhitelisted.selector);
    }
}
