// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { InboxWithEtnaCutoffs } from "src/layer1/core/impl/InboxWithEtnaCutoffs.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";

/// @title EtnaSwitchGuard
/// @notice Read-only checks that the L1 DAO batches of an Unzen to Etna switch run as actions
/// (SWITCH.md sections 3 and 7). The DAO controller checks only call success, so checks revert.
/// @custom:security-contact security@taiko.xyz
contract EtnaSwitchGuard {
    /// @notice A switch schedule (PARAM-11-12b); all fields in seconds.
    struct Schedule {
        uint48 etnaForkTime;
        /// @notice Proposals revert from `etnaForkTime - proposeMargin` on.
        uint48 proposeMargin;
        /// @notice Forced inclusions revert from `etnaForkTime - fiMargin` on.
        uint48 fiMargin;
    }

    // ---------------------------------------------------------------
    // External Functions
    // ---------------------------------------------------------------

    /// @notice The scheduling proposal's first action (SWITCH.md section 3): keeps the batch
    /// strictly before the forced-inclusion cutoff its Unzen Inbox upgrade installs.
    /// @param _etnaForkTime The fork time the batch installs.
    /// @param _proposalLead `PROPOSAL_LEAD` in seconds.
    /// @param _fiMargin The batch's `FI_MARGIN` in seconds.
    function checkDeadline(
        uint48 _etnaForkTime,
        uint48 _proposalLead,
        uint48 _fiMargin
    )
        external
        view
    {
        _checkLead(_etnaForkTime, _proposalLead, _fiMargin);
    }

    /// @notice Runs after the L1 SignalService upgrade (SWITCH.md section 3): pins the
    /// implementation and its code hash, which covers immutables without getters, and requires
    /// `usesBeaconRoots()` false, without which every L1 `saveCheckpoint` would revert.
    /// @param _signalService The L1 SignalService proxy.
    /// @param _expectedImpl The SignalService implementation the batch installs.
    /// @param _expectedCodeHash `keccak256` of that implementation's runtime code.
    function checkL1SignalService(
        address _signalService,
        address _expectedImpl,
        bytes32 _expectedCodeHash
    )
        external
        view
    {
        require(
            EssentialContract(_signalService).impl() == _expectedImpl, UnexpectedImplementation()
        );
        require(_expectedImpl.codehash == _expectedCodeHash, UnexpectedCodeHash());
        require(!EtnaSignalService(_signalService).usesBeaconRoots(), BeaconRootsUsed());
    }

    /// @notice The fork-time cross-check that ends the scheduling and postponement batches.
    /// @param _unzenInbox The Unzen Inbox proxy, on an `InboxWithEtnaCutoffs` implementation.
    /// @param _etnaInbox The EtnaInbox proxy.
    /// @param _schedule The schedule both must hold.
    /// @param _originMultisig The designated multisig the EtnaInbox must hold.
    function checkSchedule(
        address _unzenInbox,
        address _etnaInbox,
        Schedule calldata _schedule,
        address _originMultisig
    )
        external
        view
    {
        _checkSchedule(_unzenInbox, _etnaInbox, _schedule);
        require(
            IEtnaInbox(_etnaInbox).originMultisig() == _originMultisig, OriginMultisigMismatch()
        );
    }

    /// @notice The postponement batch's first action (SWITCH.md section 7). Pinning the current
    /// implementations keeps the batch from rolling back an upgrade executed after it was built.
    /// @param _unzenInbox The Unzen Inbox proxy.
    /// @param _etnaInbox The EtnaInbox proxy.
    /// @param _old The installed schedule the batch replaces.
    /// @param _new The schedule the batch installs.
    /// @param _newProposalLead The `PROPOSAL_LEAD` the new fork time must keep.
    /// @param _deadline B, the batch's exclusive inclusion deadline.
    /// @param _currentUnzenImpl The Unzen Inbox proxy's implementation the batch replaces.
    /// @param _currentEtnaImpl The EtnaInbox proxy's implementation the batch replaces.
    function checkPostponement(
        address _unzenInbox,
        address _etnaInbox,
        Schedule calldata _old,
        Schedule calldata _new,
        uint48 _newProposalLead,
        uint48 _deadline,
        address _currentUnzenImpl,
        address _currentEtnaImpl
    )
        external
        view
    {
        (, bytes32 startHash) = IEtnaInbox(_etnaInbox).etnaStart();
        require(startHash == 0, StartAlreadyWritten());
        _checkSchedule(_unzenInbox, _etnaInbox, _old);
        require(
            EssentialContract(_unzenInbox).impl() == _currentUnzenImpl
                && EssentialContract(_etnaInbox).impl() == _currentEtnaImpl,
            UnexpectedImplementation()
        );
        require(block.timestamp < _deadline, PostponementDeadlinePassed());
        uint256 maxMargin = _old.fiMargin > _old.proposeMargin ? _old.fiMargin : _old.proposeMargin;
        require(uint256(_deadline) + maxMargin <= _old.etnaForkTime, DeadlineAfterCutoff());
        require(_new.etnaForkTime > _old.etnaForkTime, ForkTimeNotLater());
        _checkLead(_new.etnaForkTime, _newProposalLead, _new.fiMargin);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Requires `_proposalLead > _fiMargin` and
    /// `block.timestamp + _proposalLead <= _etnaForkTime`.
    /// @param _etnaForkTime The fork time.
    /// @param _proposalLead The lead the batch must keep.
    /// @param _fiMargin The schedule's forced-inclusion margin.
    function _checkLead(
        uint48 _etnaForkTime,
        uint48 _proposalLead,
        uint48 _fiMargin
    )
        private
        view
    {
        require(_proposalLead > _fiMargin, ProposalLeadNotAboveFiMargin());
        require(block.timestamp + _proposalLead <= _etnaForkTime, ProposalLeadMissed());
    }

    /// @dev Requires both Inboxes to match `_schedule` and each other.
    /// @param _unzenInbox The Unzen Inbox proxy.
    /// @param _etnaInbox The EtnaInbox proxy.
    /// @param _schedule The expected schedule.
    function _checkSchedule(
        address _unzenInbox,
        address _etnaInbox,
        Schedule calldata _schedule
    )
        private
        view
    {
        uint256 forkTime = _schedule.etnaForkTime;
        require(IEtnaInbox(_etnaInbox).unzenInbox() == _unzenInbox, UnzenInboxMismatch());
        require(IEtnaInbox(_etnaInbox).etnaForkTime() == forkTime, EtnaForkTimeMismatch());
        InboxWithEtnaCutoffs unzen = InboxWithEtnaCutoffs(_unzenInbox);
        require(unzen.ETNA_FORK_TIME() == forkTime, UnzenForkTimeMismatch());
        require(
            uint256(unzen.proposeCutoff()) + _schedule.proposeMargin == forkTime,
            ProposeCutoffMismatch()
        );
        require(
            uint256(unzen.FI_CUTOFF()) + _schedule.fiMargin == forkTime,
            ForcedInclusionCutoffMismatch()
        );
        require(
            IInbox(_unzenInbox).getConfig().signalService == _etnaInbox, CheckpointPathMismatch()
        );
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error BeaconRootsUsed();
    error CheckpointPathMismatch();
    error DeadlineAfterCutoff();
    error EtnaForkTimeMismatch();
    error ForcedInclusionCutoffMismatch();
    error ForkTimeNotLater();
    error OriginMultisigMismatch();
    error PostponementDeadlinePassed();
    error ProposalLeadMissed();
    error ProposalLeadNotAboveFiMargin();
    error ProposeCutoffMismatch();
    error StartAlreadyWritten();
    error UnexpectedCodeHash();
    error UnexpectedImplementation();
    error UnzenForkTimeMismatch();
    error UnzenInboxMismatch();
}
