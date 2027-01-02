// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { InboxTestBase } from "./InboxTestBase.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { Inbox } from "src/layer1/core/impl/Inbox.sol";
import { LibInboxSetup } from "src/layer1/core/libs/LibInboxSetup.sol";

/// @notice Tests for Inbox activation and pre-activation behavior
contract InboxActivationTest is InboxTestBase {
    Inbox internal nonActivatedInbox;

    function setUp() public override {
        super.setUp();
        // Deploy a new inbox without activation for these tests
        nonActivatedInbox = _deployInbox();
    }

    function test_propose_RevertWhen_NotActivated() public {
        _setBlobHashes(1);
        IInbox.ProposeInput memory input = _defaultProposeInput();
        bytes memory encodedInput = codec.encodeProposeInput(input);

        vm.expectRevert(Inbox.ActivationRequired.selector);
        vm.prank(proposer);
        nonActivatedInbox.propose(bytes(""), encodedInput);
    }

    function test_prove_RevertWhen_NotActivated() public {
        IInbox.Transition[] memory transitions = new IInbox.Transition[](1);
        transitions[0] = IInbox.Transition({
            proposer: proposer,
            timestamp: uint48(block.timestamp),
            blockHash: keccak256("checkpoint")
        });

        IInbox.ProveInput memory input = IInbox.ProveInput({
            commitment: IInbox.Commitment({
                firstProposalId: 1,
                firstProposalParentBlockHash: bytes32(0),
                lastProposalHash: bytes32(uint256(123)),
                actualProver: prover,
                endBlockNumber: uint48(block.number),
                endStateRoot: bytes32(uint256(1)),
                transitions: transitions
            })
        });

        bytes memory encodedInput = codec.encodeProveInput(input);
        vm.expectRevert(Inbox.LastProposalIdTooLarge.selector);
        vm.prank(prover);
        nonActivatedInbox.prove(encodedInput, bytes("proof"));
    }

    function test_activate_RevertWhen_InvalidLastPacayaBlockHash() public {
        vm.expectRevert(LibInboxSetup.InvalidLastPacayaBlockHash.selector);
        nonActivatedInbox.activate(bytes32(0));
    }

    function test_activate_RevertWhen_ActivationPeriodExpired() public {
        nonActivatedInbox.activate(bytes32(uint256(1)));

        // Warp past activation window (2 hours)
        vm.warp(block.timestamp + 2 hours + 1);

        vm.expectRevert(LibInboxSetup.ActivationPeriodExpired.selector);
        nonActivatedInbox.activate(bytes32(uint256(2)));
    }

    function test_activate_allowsReactivationWithinWindow() public {
        nonActivatedInbox.activate(bytes32(uint256(1)));
        uint48 firstActivationTimestamp = nonActivatedInbox.activationTimestamp();

        // Warp within activation window
        vm.warp(block.timestamp + 1 hours);

        nonActivatedInbox.activate(bytes32(uint256(2)));

        assertEq(
            nonActivatedInbox.activationTimestamp(), firstActivationTimestamp, "timestamp unchanged"
        );
    }

    function test_getConfig_returnsImmutableConfig() public view {
        assertEq(abi.encode(inbox.getConfig()), abi.encode(config));
    }
}

/// @notice Tests for LibInboxSetup config validation
contract LibInboxSetupConfigValidationTest is InboxTestBase {
    function test_validateConfig_RevertWhen_ProofVerifierZero() public {
        config.proofVerifier = address(0);
        _expectInvalidConfig(LibInboxSetup.ProofVerifierZero.selector);
    }

    function test_validateConfig_RevertWhen_ProposerCheckerZero() public {
        config.proposerChecker = address(0);
        _expectInvalidConfig(LibInboxSetup.ProposerCheckerZero.selector);
    }

    function test_validateConfig_RevertWhen_SignalServiceZero() public {
        config.signalService = address(0);
        _expectInvalidConfig(LibInboxSetup.SignalServiceZero.selector);
    }

    function test_validateConfig_RevertWhen_BondTokenZero() public {
        config.bondToken = address(0);
        _expectInvalidConfig(LibInboxSetup.BondTokenZero.selector);
    }

    function test_validateConfig_RevertWhen_ProvingWindowZero() public {
        config.provingWindow = 0;
        _expectInvalidConfig(LibInboxSetup.ProvingWindowZero.selector);
    }

    function test_validateConfig_RevertWhen_PermissionlessProvingDelayTooSmall() public {
        config.permissionlessProvingDelay = config.provingWindow;
        _expectInvalidConfig(LibInboxSetup.PermissionlessProvingDelayTooSmall.selector);
    }

    function test_validateConfig_RevertWhen_RingBufferSizeTooSmall() public {
        config.ringBufferSize = 1; // Must be > 1
        _expectInvalidConfig(LibInboxSetup.RingBufferSizeTooSmall.selector);
    }

    function test_validateConfig_RevertWhen_BasefeeSharingPctgTooLarge() public {
        config.basefeeSharingPctg = 101; // Must be <= 100
        _expectInvalidConfig(LibInboxSetup.BasefeeSharingPctgTooLarge.selector);
    }

    function test_validateConfig_RevertWhen_ForcedInclusionFeeInGweiZero() public {
        config.forcedInclusionFeeInGwei = 0;
        _expectInvalidConfig(LibInboxSetup.ForcedInclusionFeeInGweiZero.selector);
    }

    function test_validateConfig_RevertWhen_ForcedInclusionFeeDoubleThresholdZero() public {
        config.forcedInclusionFeeDoubleThreshold = 0;
        _expectInvalidConfig(LibInboxSetup.ForcedInclusionFeeDoubleThresholdZero.selector);
    }

    function test_validateConfig_RevertWhen_PermissionlessInclusionMultiplierTooSmall() public {
        config.permissionlessInclusionMultiplier = 1; // Must be > 1
        _expectInvalidConfig(LibInboxSetup.PermissionlessInclusionMultiplierTooSmall.selector);
    }

    function _expectInvalidConfig(bytes4 _selector) private {
        vm.expectRevert(_selector);
        new Inbox(config, 0);
    }
}
