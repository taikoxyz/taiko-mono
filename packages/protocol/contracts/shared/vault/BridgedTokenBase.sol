// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../common/EssentialContract.sol";
import { IERC1822Proxiable } from "@openzeppelin/contracts/interfaces/draft-IERC1822.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";

/// @title BridgedTokenBase
/// @notice Base contract of the bridged token implementations.
/// @dev A vault deploys a bridged token as a beacon proxy with the vault as its beacon, so the
/// token follows the vault's implementation. This contract lets the token's owner choose another
/// beacon for that token.
/// @custom:security-contact security@taiko.xyz
abstract contract BridgedTokenBase is EssentialContract {
    /// @notice Changes the beacon this token reads its implementation from.
    /// @dev The owner uses it to run this token on an implementation other than the vault's, by
    /// naming a beacon that provides it, or to follow the vault again, by naming the vault. It only
    /// applies to a token deployed as a beacon proxy.
    /// @param _newBeacon The new beacon.
    function upgradeBeaconTo(address _newBeacon) external onlyOwner {
        // A token deployed as an ERC-1967 proxy never reads the beacon.
        if (_getBeacon() == address(0)) revert BTOKEN_NOT_BEACON_PROXY();

        // A token delegating to an address that does not run the token logic, such as an address
        // without code or another proxy, could succeed without doing anything. Only a UUPS logic
        // contract answers `proxiableUUID()` when called directly.
        if (_newBeacon.code.length == 0) revert BTOKEN_INVALID_BEACON();
        address newImpl = IBeacon(_newBeacon).implementation();
        if (
            newImpl.code.length == 0
                || IERC1822Proxiable(newImpl).proxiableUUID() != _IMPLEMENTATION_SLOT
        ) revert BTOKEN_INVALID_BEACON();

        _upgradeBeaconToAndCall(_newBeacon, "", false);
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error BTOKEN_INVALID_BEACON();
    error BTOKEN_NOT_BEACON_PROXY();
}
