// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Inbox } from "./Inbox.sol";
import { IUnzenProposeCutoff } from "src/layer1/etna/iface/IUnzenProposeCutoff.sol";

/// @title InboxWithEtnaCutoffs
/// @notice Stops Unzen proposals and forced inclusion submissions before the Etna fork
/// (START-10-5d).
/// @custom:security-contact security@taiko.xyz
contract InboxWithEtnaCutoffs is Inbox, IUnzenProposeCutoff {
    // ---------------------------------------------------------------
    // Immutable Variables
    // ---------------------------------------------------------------

    /// @notice The Etna fork timestamp.
    uint48 public immutable ETNA_FORK_TIME;

    /// @notice Time before the fork at which Unzen proposals stop being accepted.
    uint48 public immutable PROPOSE_MARGIN;

    /// @notice Time before the fork at which Unzen forced inclusion submissions stop.
    uint48 public immutable FI_MARGIN;

    /// @notice First L1 timestamp at which Unzen proposals revert.
    uint48 public immutable PROPOSE_CUTOFF;

    /// @notice First L1 timestamp at which Unzen forced inclusion submissions revert.
    uint48 public immutable FI_CUTOFF;

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @dev PARAM-11-12b.
    /// @param _config The live Unzen Inbox configuration, with `signalService` = the Etna Inbox.
    /// @param _etnaForkTime The canonical Etna fork timestamp.
    /// @param _proposeMargin Seconds between the proposal cutoff and the fork.
    /// @param _fiMargin Seconds between the forced inclusion submission cutoff and the fork.
    constructor(
        Config memory _config,
        uint48 _etnaForkTime,
        uint48 _proposeMargin,
        uint48 _fiMargin
    )
        Inbox(_config)
    {
        require(
            _proposeMargin >= 12 seconds
                && uint256(_fiMargin)
                    > uint256(_proposeMargin) + uint256(_config.forcedInclusionDelay)
                && _fiMargin < _etnaForkTime,
            InvalidEtnaCutoffs()
        );

        ETNA_FORK_TIME = _etnaForkTime;
        PROPOSE_MARGIN = _proposeMargin;
        FI_MARGIN = _fiMargin;
        PROPOSE_CUTOFF = _etnaForkTime - _proposeMargin;
        FI_CUTOFF = _etnaForkTime - _fiMargin;
    }

    // ---------------------------------------------------------------
    // External Functions
    // ---------------------------------------------------------------

    /// @inheritdoc IUnzenProposeCutoff
    function proposeCutoff() external view returns (uint48) {
        return PROPOSE_CUTOFF;
    }

    // ---------------------------------------------------------------
    // Internal Functions
    // ---------------------------------------------------------------

    function _checkProposeAllowed() internal view override {
        require(block.timestamp < PROPOSE_CUTOFF, ProposalsClosed());
    }

    function _checkForcedInclusionAllowed() internal view override {
        require(block.timestamp < FI_CUTOFF, ForcedInclusionsClosed());
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error InvalidEtnaCutoffs();
    error ProposalsClosed();
    error ForcedInclusionsClosed();
}
