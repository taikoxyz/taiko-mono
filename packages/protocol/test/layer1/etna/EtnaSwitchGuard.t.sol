// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { InboxWithEtnaCutoffs } from "src/layer1/core/impl/InboxWithEtnaCutoffs.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EtnaSwitchGuard } from "src/layer1/etna/switch/EtnaSwitchGuard.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import { InboxTestBase } from "test/layer1/core/inbox/InboxTestBase.sol";

/// @title EtnaSwitchGuardTest
/// @notice Each `EtnaSwitchGuard` check at its boundary and one unit past it, over the real Unzen
/// Inbox with cutoffs and a switching `EtnaInbox` (SWITCH.md sections 3 and 7); vector numbers are
/// those of rules/vectors/10.md.
contract EtnaSwitchGuardTest is InboxTestBase {
    uint48 private constant _FORK_TIME = 1_000_000;
    uint48 private constant _PROPOSE_MARGIN = 12;
    uint48 private constant _FI_MARGIN = 500;
    uint48 private constant _LEAD = 10_000;
    /// @dev The postponement's deadline B, before both installed cutoffs.
    uint48 private constant _DEADLINE = 999_400;
    uint48 private constant _NEW_FORK_TIME = 1_005_000;
    /// @dev The new lead is exactly available one second before B.
    uint48 private constant _NEW_LEAD = _NEW_FORK_TIME - (_DEADLINE - 1);
    /// @dev EIP-1967.
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address private constant _ORIGIN_MULTISIG = address(0x5AFE);
    /// @dev Zero until the start write.
    bytes32 private constant _START_HASH_SLOT = bytes32(uint256(273));

    EtnaSwitchGuard private _guard;
    EtnaInbox private _etna;

    function setUp() public override {
        super.setUp();
        _guard = new EtnaSwitchGuard();
        _etna = _deployEtna(address(inbox), _FORK_TIME);
        _installCutoffs(_FORK_TIME, address(_etna));
    }

    // ---------------------------------------------------------------
    // checkDeadline (SWITCH.md section 3, action 0)
    // ---------------------------------------------------------------

    function test_checkDeadline_OnTimeExactlyAtTheLead() external {
        vm.warp(_FORK_TIME - _LEAD);
        _guard.checkDeadline(_FORK_TIME, _LEAD, _FI_MARGIN);
    }

    function test_checkDeadline_RevertWhen_OneSecondPastTheLead() external {
        vm.warp(_FORK_TIME - _LEAD + 1);
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadMissed.selector);
        _guard.checkDeadline(_FORK_TIME, _LEAD, _FI_MARGIN);
    }

    function test_checkDeadline_RevertWhen_LeadExceedsTheForkTime() external {
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadMissed.selector);
        _guard.checkDeadline(_LEAD, _LEAD + 1, _FI_MARGIN);
    }

    /// @dev Vector 5d.f: a lead of `FI_MARGIN`, which would be on time at the cutoff, is refused.
    function test_checkDeadline_RevertWhen_AtOrAfterTheForcedInclusionCutoff() external {
        uint48 cutoff = _FORK_TIME - _FI_MARGIN;
        vm.warp(cutoff - 1);
        _guard.checkDeadline(_FORK_TIME, _FI_MARGIN + 1, _FI_MARGIN);

        vm.warp(cutoff);
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadMissed.selector);
        _guard.checkDeadline(_FORK_TIME, _FI_MARGIN + 1, _FI_MARGIN);
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadNotAboveFiMargin.selector);
        _guard.checkDeadline(_FORK_TIME, _FI_MARGIN, _FI_MARGIN);
    }

    function test_checkDeadline_RevertWhen_LeadNotAboveTheFiMargin() external {
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadNotAboveFiMargin.selector);
        _guard.checkDeadline(_FORK_TIME, _FI_MARGIN, _FI_MARGIN);
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadNotAboveFiMargin.selector);
        _guard.checkDeadline(_FORK_TIME, _FI_MARGIN - 1, _FI_MARGIN);
    }

    // ---------------------------------------------------------------
    // checkL1SignalService (SWITCH.md section 3, action 2)
    // ---------------------------------------------------------------

    function test_checkL1SignalService_AcceptsTheL1Implementation() external {
        address impl = _installL1EtnaSignalService();
        _guard.checkL1SignalService(address(signalService), impl, impl.codehash);
    }

    function test_checkL1SignalService_RevertWhen_UnexpectedImplementation() external {
        address impl = _installL1EtnaSignalService();
        vm.expectRevert(EtnaSwitchGuard.UnexpectedImplementation.selector);
        _guard.checkL1SignalService(address(signalService), address(_etna), impl.codehash);
    }

    function test_checkL1SignalService_RevertWhen_UnexpectedCodeHash() external {
        address impl = _installL1EtnaSignalService();
        address otherSyncer =
            address(new EtnaSignalService(Bob, REMOTE_SIGNAL_SERVICE, address(0), false));
        vm.expectRevert(EtnaSwitchGuard.UnexpectedCodeHash.selector);
        _guard.checkL1SignalService(address(signalService), impl, otherSyncer.codehash);
    }

    function test_checkL1SignalService_RevertWhen_UsesBeaconRoots() external {
        address impl =
            address(new EtnaSignalService(address(_etna), REMOTE_SIGNAL_SERVICE, address(0), true));
        signalService.upgradeTo(impl);
        vm.expectRevert(EtnaSwitchGuard.BeaconRootsUsed.selector);
        _guard.checkL1SignalService(address(signalService), impl, impl.codehash);
    }

    /// @dev The Unzen implementation has no `usesBeaconRoots()`.
    function test_checkL1SignalService_RevertWhen_NotTheEtnaSignalService() external {
        address impl = signalService.impl();
        vm.expectRevert();
        _guard.checkL1SignalService(address(signalService), impl, impl.codehash);
    }

    // ---------------------------------------------------------------
    // checkSchedule (the fork-time cross-check)
    // ---------------------------------------------------------------

    function test_checkSchedule_AcceptsTheInstalledSchedule() external view {
        _guard.checkSchedule(address(inbox), address(_etna), _schedule(), _ORIGIN_MULTISIG);
    }

    function test_checkSchedule_RevertWhen_EtnaInboxNamesAnotherUnzenInbox() external {
        EtnaInbox other = _deployEtna(address(signalService), _FORK_TIME);
        vm.expectRevert(EtnaSwitchGuard.UnzenInboxMismatch.selector);
        _guard.checkSchedule(address(inbox), address(other), _schedule(), _ORIGIN_MULTISIG);
    }

    function test_checkSchedule_RevertWhen_EtnaForkTimeDiffers() external {
        EtnaSwitchGuard.Schedule memory schedule = _schedule();
        schedule.etnaForkTime += 1;
        vm.expectRevert(EtnaSwitchGuard.EtnaForkTimeMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), schedule, _ORIGIN_MULTISIG);
    }

    function test_checkSchedule_RevertWhen_UnzenForkTimeDiffers() external {
        _installCutoffs(_FORK_TIME + 1, address(_etna));
        vm.expectRevert(EtnaSwitchGuard.UnzenForkTimeMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), _schedule(), _ORIGIN_MULTISIG);
    }

    function test_checkSchedule_RevertWhen_ProposeCutoffDiffers() external {
        EtnaSwitchGuard.Schedule memory schedule = _schedule();
        schedule.proposeMargin += 1;
        vm.expectRevert(EtnaSwitchGuard.ProposeCutoffMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), schedule, _ORIGIN_MULTISIG);
    }

    function test_checkSchedule_RevertWhen_ForcedInclusionCutoffDiffers() external {
        EtnaSwitchGuard.Schedule memory schedule = _schedule();
        schedule.fiMargin += 1;
        vm.expectRevert(EtnaSwitchGuard.ForcedInclusionCutoffMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), schedule, _ORIGIN_MULTISIG);
    }

    function test_checkSchedule_RevertWhen_OriginMultisigDiffers() external {
        vm.expectRevert(EtnaSwitchGuard.OriginMultisigMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), _schedule(), Carol);
        vm.expectRevert(EtnaSwitchGuard.OriginMultisigMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), _schedule(), address(0));
    }

    function test_checkSchedule_RevertWhen_UnzenSavesCheckpointsElsewhere() external {
        _installCutoffs(_FORK_TIME, address(signalService));
        vm.expectRevert(EtnaSwitchGuard.CheckpointPathMismatch.selector);
        _guard.checkSchedule(address(inbox), address(_etna), _schedule(), _ORIGIN_MULTISIG);
    }

    // ---------------------------------------------------------------
    // checkPostponement (SWITCH.md section 7)
    // ---------------------------------------------------------------

    /// @dev 5d.j: one second before B, with the new lead exactly available.
    function test_checkPostponement_AcceptsUntilTheDeadline() external {
        vm.warp(_DEADLINE - 1);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _NEW_LEAD, _DEADLINE);
    }

    /// @dev Even an upgrade that keeps the schedule must make the batch revert.
    function test_checkPostponement_RevertWhen_AProxyUsesAnotherImplementation() external {
        vm.warp(_DEADLINE - 1);
        EtnaSwitchGuard.Schedule memory next = _schedule();
        next.etnaForkTime = _NEW_FORK_TIME;
        address unzenImpl = EssentialContract(address(inbox)).impl();
        address etnaImpl = EssentialContract(address(_etna)).impl();
        _guard.checkPostponement(
            address(inbox),
            address(_etna),
            _schedule(),
            next,
            _NEW_LEAD,
            _DEADLINE,
            unzenImpl,
            etnaImpl
        );

        _installCutoffs(_FORK_TIME, address(_etna));
        vm.expectRevert(EtnaSwitchGuard.UnexpectedImplementation.selector);
        _guard.checkPostponement(
            address(inbox),
            address(_etna),
            _schedule(),
            next,
            _NEW_LEAD,
            _DEADLINE,
            unzenImpl,
            etnaImpl
        );

        unzenImpl = EssentialContract(address(inbox)).impl();
        vm.expectRevert(EtnaSwitchGuard.UnexpectedImplementation.selector);
        _guard.checkPostponement(
            address(inbox), address(_etna), _schedule(), next, _NEW_LEAD, _DEADLINE, unzenImpl, Bob
        );
    }

    /// @dev Vector 5d.f for the replacement cutoffs.
    function test_checkPostponement_RevertWhen_NewLeadNotAboveTheNewFiMargin() external {
        uint48 cutoff = _FORK_TIME - _FI_MARGIN;
        vm.warp(cutoff - 1);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _FI_MARGIN + 1, cutoff);
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadNotAboveFiMargin.selector);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _FI_MARGIN, cutoff);
    }

    /// @dev 5d.k: submitted before B, included at it.
    function test_checkPostponement_RevertWhen_IncludedAtTheDeadline() external {
        vm.warp(_DEADLINE);
        vm.expectRevert(EtnaSwitchGuard.PostponementDeadlinePassed.selector);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _NEW_LEAD - 1, _DEADLINE);
    }

    /// @dev 5d.k.
    function test_checkPostponement_RevertWhen_StartWritten() external {
        vm.store(address(_etna), _START_HASH_SLOT, bytes32(uint256(1)));
        (, bytes32 startHash) = _etna.etnaStart();
        assertEq(startHash, bytes32(uint256(1)), "start hash");
        vm.warp(_DEADLINE - 1);
        vm.expectRevert(EtnaSwitchGuard.StartAlreadyWritten.selector);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _NEW_LEAD, _DEADLINE);
    }

    /// @dev 5d.k.
    function test_checkPostponement_RevertWhen_OldScheduleDiffers() external {
        vm.warp(_DEADLINE - 1);
        EtnaSwitchGuard.Schedule memory old = _schedule();
        old.etnaForkTime -= 1;
        vm.expectRevert(EtnaSwitchGuard.EtnaForkTimeMismatch.selector);
        _checkPostponement(old, _NEW_FORK_TIME, _NEW_LEAD, _DEADLINE);

        old = _schedule();
        old.fiMargin -= 1;
        vm.expectRevert(EtnaSwitchGuard.ForcedInclusionCutoffMismatch.selector);
        _checkPostponement(old, _NEW_FORK_TIME, _NEW_LEAD, _DEADLINE);
    }

    /// @dev B may equal the earlier installed cutoff C but not exceed it.
    function test_checkPostponement_RevertWhen_DeadlineAfterTheEarlierCutoff() external {
        uint48 cutoff = _FORK_TIME - _FI_MARGIN;
        vm.warp(cutoff - 1);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _FI_MARGIN + 1, cutoff);
        vm.expectRevert(EtnaSwitchGuard.DeadlineAfterCutoff.selector);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _FI_MARGIN + 1, cutoff + 1);
    }

    function test_checkPostponement_RevertWhen_NewForkTimeNotLater() external {
        vm.warp(_DEADLINE - 1);
        vm.expectRevert(EtnaSwitchGuard.ForkTimeNotLater.selector);
        _checkPostponement(_schedule(), _FORK_TIME, 1, _DEADLINE);
    }

    /// @dev 5d.k.
    function test_checkPostponement_RevertWhen_NewLeadMissed() external {
        vm.warp(_DEADLINE - 1);
        vm.expectRevert(EtnaSwitchGuard.ProposalLeadMissed.selector);
        _checkPostponement(_schedule(), _NEW_FORK_TIME, _NEW_LEAD + 1, _DEADLINE);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _checkPostponement(
        EtnaSwitchGuard.Schedule memory _old,
        uint48 _newForkTime,
        uint48 _newLead,
        uint48 _deadline
    )
        private
        view
    {
        EtnaSwitchGuard.Schedule memory next = _schedule();
        next.etnaForkTime = _newForkTime;
        _guard.checkPostponement(
            address(inbox),
            address(_etna),
            _old,
            next,
            _newLead,
            _deadline,
            _implementationOf(address(inbox)),
            _implementationOf(address(_etna))
        );
    }

    /// @dev A cheatcode read, so a pending `expectRevert` still applies to the guard call.
    function _implementationOf(address _proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(_proxy, _IMPLEMENTATION_SLOT))));
    }

    function _schedule() private pure returns (EtnaSwitchGuard.Schedule memory) {
        return EtnaSwitchGuard.Schedule({
            etnaForkTime: _FORK_TIME, proposeMargin: _PROPOSE_MARGIN, fiMargin: _FI_MARGIN
        });
    }

    function _installL1EtnaSignalService() private returns (address impl_) {
        impl_ = address(
            new EtnaSignalService(address(_etna), REMOTE_SIGNAL_SERVICE, address(0), false)
        );
        signalService.upgradeTo(impl_);
    }

    /// @dev `prove` saves its checkpoints in `_checkpointStore`.
    function _installCutoffs(uint48 _forkTime, address _checkpointStore) private {
        IInbox.Config memory cutoffConfig = config;
        cutoffConfig.signalService = _checkpointStore;
        inbox.upgradeTo(
            address(new InboxWithEtnaCutoffs(cutoffConfig, _forkTime, _PROPOSE_MARGIN, _FI_MARGIN))
        );
    }

    /// @dev A switching implementation; the guard reads only its immutables and its start.
    function _deployEtna(address _unzenInbox, uint48 _forkTime) private returns (EtnaInbox) {
        return new EtnaInbox(
            IEtnaInbox.Config({
                proofVerifier: address(verifier),
                signalService: address(signalService),
                etnaStaking: 0x1670010000000000000000000000000000010003,
                l2ChainId: 167_001,
                maxBatchBlocks: 1000,
                forcedInclusionFeeInGwei: 1,
                forcedInclusionFeeDoubleThreshold: 1,
                protocolFeeRecipient: Emma,
                unzenInbox: _unzenInbox,
                etnaForkTime: _forkTime,
                originMultisig: _ORIGIN_MULTISIG,
                unsettledLimit: 151_200
            })
        );
    }
}
