// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./ComposeVerifier.sol";

/// @title SgxAndZkVerifier
/// @notice Requires exactly two sub-proofs: one SGX proof (SGX_GETH or SGX_RETH) and one ZK proof
/// (RISC0 or SP1).
/// @dev RISC0 + SP1 and SGX_GETH + SGX_RETH are both rejected. `ComposeVerifier.verifyProof`
/// requires strictly ascending verifier IDs, and both SGX IDs sort below both ZK IDs, so the SGX
/// proof is always at index 0 and the ZK proof at index 1.
/// @custom:security-contact security@taiko.xyz
contract SgxAndZkVerifier is ComposeVerifier {
    constructor(
        address _sgxGethVerifier,
        address _sgxRethVerifier,
        address _risc0RethVerifier,
        address _sp1RethVerifier
    )
        ComposeVerifier(
            _sgxGethVerifier,
            address(0),
            address(0),
            _sgxRethVerifier,
            _risc0RethVerifier,
            _sp1RethVerifier
        )
    { }

    function areVerifiersSufficient(address[] memory _verifiers)
        internal
        view
        override
        returns (bool)
    {
        if (_verifiers.length != 2) return false;

        return (_verifiers[0] == sgxGethVerifier || _verifiers[0] == sgxRethVerifier)
            && (_verifiers[1] == risc0RethVerifier || _verifiers[1] == sp1RethVerifier);
    }
}
