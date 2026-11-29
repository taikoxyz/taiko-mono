// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @title SignalService_ReadingRemoteStorageWithCache
/// @notice Test double that links two signal services living in the same test EVM and keeps the
/// production received-signal cache.
/// @dev Mirrors `SignalService._verifySignalReceived`, which is private, with one substitution: a
/// non-empty proof is not decoded and checked against a checkpoint, the slot it would attest to is
/// read directly from the remote signal service instead. Everything around that check follows
/// production: `proveSignalReceived` verifies and then writes `_receivedSignals`, an empty proof
/// passes only if that cache entry exists, and `verifySignalReceived` never writes.
/// @dev Use this instead of `SignalService_ReadingRemoteStorage` when a test depends on the cache.
/// That double ignores the cache altogether, so it can neither show that a caller leaves the cache
/// unwritten nor serve a signal from it.
/// @custom:security-contact security@taiko.xyz
contract SignalService_ReadingRemoteStorageWithCache is SignalService {
    /// @notice Creates the double.
    /// @dev The parameters are not named after the base contract's `_authorizedSyncer` and
    /// `_remoteSignalService` immutables, which they would shadow.
    /// @param _syncer Address that can save checkpoints to this contract.
    /// @param _remote Address of the remote signal service, whose storage stands in for proofs.
    /// @param _pauser Address authorized to pause alongside the owner. May be zero.
    constructor(
        address _syncer,
        address _remote,
        address _pauser
    )
        SignalService(_syncer, _remote, _pauser)
    { }

    /// @inheritdoc ISignalService
    function proveSignalReceived(
        uint64 _chainId,
        address _app,
        bytes32 _signal,
        bytes calldata _proof
    )
        external
        override
        whenNotPaused
        returns (uint256)
    {
        _checkSignalReceived(_chainId, _app, _signal, _proof);
        _receivedSignals[VERSION][getSignalSlot(_chainId, _app, _signal)] = true;
        return 0;
    }

    /// @inheritdoc ISignalService
    function verifySignalReceived(
        uint64 _chainId,
        address _app,
        bytes32 _signal,
        bytes calldata _proof
    )
        external
        view
        override
        whenNotPaused
    {
        _checkSignalReceived(_chainId, _app, _signal, _proof);
    }

    /// @dev Reverts unless the signal was received: with an empty proof it must be in the cache,
    /// otherwise the remote signal service must hold it in the slot a proof would have attested to.
    /// @param _chainId The chain the signal was sent on.
    /// @param _app The address that sent the signal.
    /// @param _signal The signal.
    /// @param _proof The proof. Only its emptiness matters.
    function _checkSignalReceived(
        uint64 _chainId,
        address _app,
        bytes32 _signal,
        bytes calldata _proof
    )
        private
        view
    {
        require(_app != address(0), ZERO_ADDRESS());
        require(_signal != bytes32(0), ZERO_VALUE());

        bytes32 slot = getSignalSlot(_chainId, _app, _signal);
        if (_proof.length == 0) {
            require(_receivedSignals[VERSION][slot], SS_SIGNAL_NOT_RECEIVED());
            return;
        }

        require(ISignalService(_remoteSignalService).isSignalSent(slot), SS_SIGNAL_NOT_RECEIVED());
    }
}
