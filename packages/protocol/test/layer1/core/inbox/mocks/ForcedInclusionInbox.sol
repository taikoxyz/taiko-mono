// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Inbox } from "src/layer1/core/impl/Inbox.sol";
import { LibBlobs } from "src/layer1/core/libs/LibBlobs.sol";

/// @dev Inbox with forced inclusion enabled, to test how queued forced inclusions are processed.
contract ForcedInclusionInbox is Inbox {
    constructor(Config memory _config) Inbox(_config, 0) { }

    function saveForcedInclusion(LibBlobs.BlobReference memory _blobReference)
        external
        payable
        override
    {
        _saveForcedInclusion(_blobReference);
    }
}
