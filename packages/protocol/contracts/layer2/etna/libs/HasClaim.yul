// SPDX-License-Identifier: MIT

/// @title HasClaim
/// @notice EIP-8141's HASCLAIM instruction as a contract, for Solidity code until solc supports the
/// instruction. The calldata is a verifier's address as a word, then a claim. Returns 1 if a proof
/// frame of the transaction proves the claim under the verifier, or else 0.
/// @dev In a transaction without frames the instruction halts, so the call fails.
/// @custom:security-contact security@taiko.xyz
object "HasClaim" {
    code {
        datacopy(0, dataoffset("runtime"), datasize("runtime"))
        return(0, datasize("runtime"))
    }
    object "runtime" {
        code {
            let length := sub(calldatasize(), 0x20)
            calldatacopy(0, 0x20, length)
            mstore(0, verbatim_3i_1o(hex"b4", calldataload(0), 0, length))
            return(0, 0x20)
        }
    }
}
