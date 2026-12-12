// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../common/EssentialContract.sol";
import "../libs/LibNames.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20VotesUpgradeable.sol";

/// @notice TaikoToken was `EssentialContract, ERC20SnapshotUpgradeable, ERC20VotesUpgradeable`.
/// We use this contract to take 50 more slots to remove `ERC20SnapshotUpgradeable` from the parent
/// contract list.
abstract contract TaikoTokenBase0 is EssentialContract {
    // solhint-disable var-name-mixedcase
    uint256[50] private __slots_previously_used_by_ERC20SnapshotUpgradeable;
}

/// @title TaikoTokenBase
/// @notice The base contract for both the canonical and the bridged Taiko token.
/// @custom:security-contact security@taiko.xyz
abstract contract TaikoTokenBase is TaikoTokenBase0, ERC20VotesUpgradeable {
    /// @notice Whether ECDSA permits and delegations require a signer with empty code.
    bool public immutable restrictECDSA;

    uint256[50] private __gap;

    /// @param _restrictECDSA Reject signature authorizations for accounts with code on this chain.
    constructor(bool _restrictECDSA) {
        restrictECDSA = _restrictECDSA;
    }

    function clock() public view override returns (uint48) {
        return SafeCastUpgradeable.toUint48(block.timestamp);
    }

    // solhint-disable-next-line func-name-mixedcase
    function CLOCK_MODE() public pure override returns (string memory) {
        // See https://eips.ethereum.org/EIPS/eip-6372
        return "mode=timestamp";
    }

    function symbol() public pure override returns (string memory) {
        return "TAIKO";
    }

    /// @dev Both permit and delegateBySig consume this nonce. An account with code may have
    /// retired its ECDSA key. In restricted mode it must call approve or delegate directly.
    /// @param _owner The permit owner or the recovered delegation signer.
    /// @return current_ The nonce consumed by the signature.
    function _useNonce(address _owner) internal override returns (uint256 current_) {
        if (restrictECDSA && _owner.code.length != 0) revert TT_SIGNER_HAS_CODE();
        return super._useNonce(_owner);
    }

    error TT_SIGNER_HAS_CODE();
}
