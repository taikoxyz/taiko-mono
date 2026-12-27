// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Inbox } from "src/layer1/core/impl/Inbox.sol";
import { LibBlobs } from "src/layer1/core/libs/LibBlobs.sol";

import "./DevnetInbox_Layout.sol"; // DO NOT DELETE

/// @title DevnetInbox
/// @dev This contract extends the base Inbox contract with the devnet configuration.
/// @custom:security-contact security@taiko.xyz
contract DevnetInbox is Inbox {
    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------
    /// @dev Ring buffer size for storing proposal hashes.
    uint48 private constant _RING_BUFFER_SIZE = 100;

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    constructor(
        address _proofVerifier,
        address _proposerChecker,
        address _proverWhitelist,
        address _signalService,
        address _bondToken
    )
        // See `MainnetInbox.sol` for details on the configuration.
        Inbox(
            Config({
                proofVerifier: _proofVerifier,
                proposerChecker: _proposerChecker,
                proverWhitelist: _proverWhitelist,
                signalService: _signalService,
                bondToken: _bondToken,
                minBond: 0,
                livenessBond: 0,
                withdrawalDelay: 1 weeks,
                provingWindow: 4 hours,
                permissionlessProvingDelay: 5 days,
                maxProofSubmissionDelay: 3 minutes,
                ringBufferSize: _RING_BUFFER_SIZE,
                basefeeSharingPctg: 100,
                forcedInclusionDelay: 0 seconds, // Devnet: immediate forced inclusion for faster testing
                forcedInclusionFeeInGwei: 1_000_000,
                forcedInclusionFeeDoubleThreshold: 50,
                permissionlessInclusionMultiplier: 160
            }),
            0
        )
    { }

    // ---------------------------------------------------------------
    // External Functions
    // ---------------------------------------------------------------

    /// @inheritdoc Inbox
    /// @dev Forced inclusion stays enabled on devnets, so that the client tests can cover it.
    function saveForcedInclusion(LibBlobs.BlobReference memory _blobReference)
        external
        payable
        override
    {
        _saveForcedInclusion(_blobReference);
    }
}
