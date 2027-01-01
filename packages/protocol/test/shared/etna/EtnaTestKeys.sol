// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title EtnaTestKeys
/// @notice Numbers the Etna consensus keys of the tests.
/// @dev Nobody holds these keys. A test names the signatures that a transaction proves instead of
/// making them.
library EtnaTestKeys {
    /// @dev Returns the 40-byte public key number `_pk`.
    /// @param _pk The key's number, in [1, 2^128).
    /// @return The public key.
    function publicKey(uint256 _pk) internal pure returns (bytes memory) {
        (bytes32 ckHead, bytes8 ckTail) = fallbackKey(_pk);
        return bytes.concat(ckHead, ckTail);
    }

    /// @dev Returns key number `_pk` as an Inbox fallback key. The keys ascend with their numbers.
    /// @param _pk The key's number, in [1, 2^128).
    /// @return ckHead_ The first 32 bytes.
    /// @return ckTail_ The last 8 bytes.
    function fallbackKey(uint256 _pk) internal pure returns (bytes32 ckHead_, bytes8 ckTail_) {
        bytes32 hash = keccak256(abi.encode("etna test key", _pk));
        ckHead_ = bytes32(_pk << 128 | uint256(hash) >> 128);
        ckTail_ = bytes8(hash << 128);
    }

    /// @dev Returns the address of key number `_pk`.
    /// @param _pk The key's number, in [1, 2^128).
    /// @return The key address.
    function ckAddr(uint256 _pk) internal pure returns (address) {
        return address(uint160(uint256(keccak256(publicKey(_pk)))));
    }
}
