// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proxy } from "@openzeppelin/contracts/proxy/Proxy.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { StorageSlot } from "@openzeppelin/contracts/utils/StorageSlot.sol";

/// @title BridgedTokenForwarder
/// @notice Lets a bridged token that was deployed as an ERC-1967 proxy follow its vault's bridged
/// token implementation, the way the tokens deployed as beacon proxies do.
/// @dev A vault deploys bridged tokens as beacon proxies of itself (see `BaseVault`), so upgrading
/// the vault switches all of them at once. A token deployed earlier is an ERC-1967 proxy: its code
/// cannot change, and it delegates every call to the address in its own implementation slot. Once
/// that slot holds this contract, every call to the token is delegated on to the implementation
/// the beacon names at that moment, in the token's own storage and with the original caller and
/// value. The token then follows the vault exactly as a beacon proxy does. One forwarder serves
/// every legacy token of one vault.
///
/// A token moves here through the `upgradeTo` or `upgradeToAndCall` of its running implementation,
/// which accepts this contract because it answers `proxiableUUID()`.
///
/// The forwarder answers five functions itself instead of forwarding them: `upgradeTo`,
/// `upgradeToAndCall`, `proxiableUUID`, `beacon` and `checkBeacon`. An implementation function
/// with the same selector as one of them is unreachable through a forwarded token.
///
/// The implementation's own upgrade functions cannot work behind a forwarder, because they
/// require the token's implementation slot to hold the implementation itself. Through the
/// forwarder's, the token's owner can still move a single token to another implementation or
/// forwarder, and back. They read the owner from the token's storage and never call the beacon,
/// so they keep working when the beacon does not.
///
/// What the forwarder relies on:
/// - every bridged token implementation keeps OpenZeppelin's `OwnableUpgradeable._owner` at
///   storage slot 51, where all of them have had it since genesis (see the `*_Layout.sol` files).
///   An implementation that kept anything else there would give the per-token upgrade, and so
///   the token, to whichever address that value names;
/// - the beacon keeps answering `implementation()` with a deployed bridged token implementation.
///   While it does not answer, or names an address without code or this forwarder, every forwarded
///   call reverts. Any other contract it names is run as it is, on the token's storage. A vault
///   accepts as its token implementation any contract that answers `proxiableUUID()` when called
///   directly, which a forwarder does too, so a vault must never name one: this forwarder rejects
///   being named itself, but cannot tell when the beacon names another forwarder.
/// @custom:security-contact security@taiko.xyz
contract BridgedTokenForwarder is Proxy, UUPSUpgradeable {
    // ---------------------------------------------------------------
    // Constants and Immutable Variables
    // ---------------------------------------------------------------

    /// @dev The storage slot of `OwnableUpgradeable._owner` in every bridged token.
    bytes32 private constant _OWNER_SLOT = bytes32(uint256(51));

    /// @notice The beacon that names the implementation calls are forwarded to: the vault that
    /// deployed the tokens this forwarder serves.
    address public immutable beacon;

    /// @dev This contract's own address, which differs from `address(this)` exactly when the code
    /// runs through a delegatecall.
    address private immutable _self = address(this);

    // ---------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------

    /// @param _beacon The beacon to follow. It does not have to answer `implementation()` yet.
    constructor(address _beacon) {
        if (_beacon.code.length == 0) revert BTF_INVALID_BEACON();
        beacon = _beacon;
    }

    // ---------------------------------------------------------------
    // External & Public Functions
    // ---------------------------------------------------------------

    /// @notice Reverts unless this forwarder follows `_beacon` and `_beacon` names an
    /// implementation with code right now.
    /// @dev For whoever is about to point tokens at this forwarder: called first in the same
    /// batch, it stops the batch when the forwarder belongs to another vault, or when its vault
    /// cannot run a token yet.
    /// @param _beacon The vault whose tokens are about to move to this forwarder.
    function checkBeacon(address _beacon) external view {
        if (_beacon != beacon) revert BTF_BEACON_MISMATCH();
        _implementation();
    }

    // ---------------------------------------------------------------
    // Internal Functions
    // ---------------------------------------------------------------

    /// @dev Only the token's owner upgrades it. The owner is read from the token's storage, not
    /// through the implementation, so that an upgrade does not depend on the beacon.
    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != StorageSlot.getAddressSlot(_OWNER_SLOT).value) {
            revert BTF_ACCESS_DENIED();
        }
    }

    /// @dev Forwarding is for tokens only. Called directly, the forwarder would run the token
    /// logic on its own, uninitialized storage, which anyone could then initialize.
    function _beforeFallback() internal view override {
        if (address(this) == _self) revert BTF_NOT_DELEGATED();
    }

    /// @dev The implementation the beacon names. A delegatecall to an address without code
    /// succeeds without doing anything, which a token must never report as a transfer. A beacon
    /// that named this forwarder would send every call round in a circle, to fail without revert
    /// data once the gas passed on ran out.
    /// @return impl_ The implementation to delegate the current call to.
    function _implementation() internal view override returns (address impl_) {
        impl_ = IBeacon(beacon).implementation();
        if (impl_.code.length == 0 || impl_ == _self) revert BTF_INVALID_IMPL();
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error BTF_ACCESS_DENIED();
    error BTF_BEACON_MISMATCH();
    error BTF_INVALID_BEACON();
    error BTF_INVALID_IMPL();
    error BTF_NOT_DELEGATED();
}
