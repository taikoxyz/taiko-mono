// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ComposeVerifier } from "../verifiers/compose/ComposeVerifier.sol";

/// @title DevnetAnyVerifier
/// @notice Etna devnet composition that requires at least one configured subproof to verify.
/// @dev MUST NOT be used on mainnet or public testnets. Production uses ZkRequiredVerifier.
///
/// @dev ComposeVerifier requires strictly increasing verifier IDs and successful verification of
/// every supplied subproof. A zero address disables its verifier type.
/// @custom:security-contact security@taiko.xyz
contract DevnetAnyVerifier is ComposeVerifier {
    /// @notice Sets the sub-verifier addresses for this devnet composition.
    /// @param _sgxGethVerifier The SGX Geth verifier address.
    /// @param _tdxGethVerifier The TDX Geth verifier address.
    /// @param _opVerifier The OP verifier address.
    /// @param _sgxRethVerifier The SGX Reth verifier address.
    /// @param _risc0RethVerifier The RISC Zero Reth verifier address.
    /// @param _sp1RethVerifier The SP1 Reth verifier address.
    constructor(
        address _sgxGethVerifier,
        address _tdxGethVerifier,
        address _opVerifier,
        address _sgxRethVerifier,
        address _risc0RethVerifier,
        address _sp1RethVerifier
    )
        ComposeVerifier(
            _sgxGethVerifier,
            _tdxGethVerifier,
            _opVerifier,
            _sgxRethVerifier,
            _risc0RethVerifier,
            _sp1RethVerifier
        )
    { }

    /// @dev Requires at least one verified subproof after ComposeVerifier completes verification.
    /// @param _verifiers The verifiers that successfully checked their supplied subproofs.
    /// @return sufficient_ Whether the verified set is nonempty.
    function areVerifiersSufficient(address[] memory _verifiers)
        internal
        pure
        override
        returns (bool sufficient_)
    {
        return _verifiers.length != 0;
    }
}
