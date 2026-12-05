// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";

/// @title EtnaSignalServiceUpgradeGuard
/// @notice Stateless checks around the L2 readiness message's `SignalService` upgrade (SWITCH.md
/// section 3). Each check reverts on failure so the whole batch reverts and stays retriable.
/// @custom:security-contact security@taiko.xyz
contract EtnaSignalServiceUpgradeGuard {
    /// @notice The canonical EIP-4788 beacon roots contract.
    address public constant BEACON_ROOTS = 0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02;

    /// @notice `keccak256` of the canonical EIP-4788 runtime bytecode.
    bytes32 public constant BEACON_ROOTS_CODE_HASH =
        0xf57acd40259872606d76197ef052f3d35588dadf919ee1f0e3cb9b62d3f4b02c;

    /// @notice Reverts unless `_proxy` still uses `_preEtnaImpl` and EIP-4788 is canonical and
    /// returns a zero root for this block, i.e. the block is before Etna.
    /// @param _proxy The L2 `SignalService` proxy.
    /// @param _preEtnaImpl The implementation the proxy must still use.
    function checkBeforeUpgrade(address _proxy, address _preEtnaImpl) external view {
        if (EssentialContract(_proxy).impl() != _preEtnaImpl) revert UnexpectedImplementation();
        if (BEACON_ROOTS.codehash != BEACON_ROOTS_CODE_HASH) revert BeaconRootsCodeMismatch();
        // A timestamp without an entry reverts.
        (bool ok, bytes memory ret) = BEACON_ROOTS.staticcall(abi.encode(block.timestamp));
        if (!ok || ret.length != 32 || abi.decode(ret, (bytes32)) != 0) revert NotBeforeEtna();
    }

    /// @notice Reverts unless `_proxy` uses `_expectedImpl` with `_expectedCodeHash` and
    /// `usesBeaconRoots()` is true.
    /// @dev The code hash pins the immutables that have no getters (syncer, remote, pauser).
    /// @param _proxy The L2 `SignalService` proxy.
    /// @param _expectedImpl The Etna L2 `SignalService` implementation, an `EtnaSignalService`.
    /// @param _expectedCodeHash `keccak256` of that implementation's runtime code.
    function checkAfterUpgrade(
        address _proxy,
        address _expectedImpl,
        bytes32 _expectedCodeHash
    )
        external
        view
    {
        if (EssentialContract(_proxy).impl() != _expectedImpl) revert UnexpectedImplementation();
        if (_expectedImpl.codehash != _expectedCodeHash) revert UnexpectedCodeHash();
        if (!EtnaSignalService(_proxy).usesBeaconRoots()) revert BeaconRootsUnused();
    }

    // ---------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------

    error BeaconRootsCodeMismatch();
    error BeaconRootsUnused();
    error NotBeforeEtna();
    error UnexpectedCodeHash();
    error UnexpectedImplementation();
}
