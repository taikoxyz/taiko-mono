// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "src/shared/signal/SignalService.sol";

/// @notice Test helper that bypasses proof verification
contract SignalService_WithoutProofVerification is SignalService {
    constructor(
        address authorizedSyncer,
        address remoteSignalService,
        address pauser
    )
        SignalService(authorizedSyncer, remoteSignalService, pauser)
    { }

    function verifySignalReceived(
        uint64, /*srcChainId*/
        address _app,
        bytes32, /*signal*/
        bytes calldata /*proof*/
    )
        public
        pure
        override
    {
        // Skip proof verification for testing, but keep rejecting the zero address as the real
        // signal service does: the bridge relies on that to tell a signal service that verifies
        // from one that executes no code.
        require(_app != address(0), ZERO_ADDRESS());
    }
}
