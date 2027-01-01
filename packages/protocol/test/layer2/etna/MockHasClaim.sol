// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title MockHasClaim
/// @notice Stands in for `HasClaim.yul`, since the EVM of the tests has no HASCLAIM instruction.
contract MockHasClaim {
    uint256 private _transaction;
    mapping(uint256 transaction => mapping(bytes32 claimHash => bool proven)) private _proven;

    /// @dev Starts a transaction whose proof frames prove these claims and no other.
    /// @param _claims The claims, each after its verifier's address as a word.
    function startTransaction(bytes[] calldata _claims) external {
        ++_transaction;
        for (uint256 i; i < _claims.length; ++i) {
            _proven[_transaction][keccak256(_claims[i])] = true;
        }
    }

    fallback(bytes calldata _claim) external returns (bytes memory) {
        return abi.encode(_proven[_transaction][keccak256(_claim)]);
    }
}
