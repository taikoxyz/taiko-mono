// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title LibEtnaKeys
/// @notice The leanSPHINCS consensus keys of the Etna staking contract, and the signatures that a
/// transaction proves for them.
/// @dev A key has 40 bytes. The contract keeps it as its first 32 bytes, the head, and its last 8,
/// the tail, so that a key and its voting power fit in two storage words.
/// @custom:security-contact security@taiko.xyz
library LibEtnaKeys {
    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------

    /// @dev EIP-8141's `LEANSPHINCS_VERIFIER`. The EIP is a draft, so this address and the claim
    /// format can still change.
    address internal constant LEANSPHINCS_VERIFIER = address(0x81a3);

    /// @dev `HasClaim.yul`, as the deterministic deployment proxy
    /// 0x4e59b44847b379578588920cA78FbF26c0B4956C deploys it with a zero salt.
    address internal constant HAS_CLAIM = 0xd5b43CaA86dc62a3eA56960E19F8A74fc73d5d32;

    /// @dev The first two bytes of a claim: the lengths of its key and of its message.
    bytes2 private constant _CLAIM_LENGTHS = 0x2828;

    // ---------------------------------------------------------------
    // Internal functions
    // ---------------------------------------------------------------

    /// @dev Splits a consensus key. The zero key is invalid.
    /// @param _publicKey The 40-byte key.
    /// @return ckHead_ The first 32 bytes.
    /// @return ckTail_ The last 8 bytes.
    function parsePublicKey(bytes calldata _publicKey)
        internal
        pure
        returns (bytes32 ckHead_, bytes8 ckTail_)
    {
        require(_publicKey.length == 40, InvalidPublicKey());
        ckHead_ = bytes32(_publicKey[:32]);
        ckTail_ = bytes8(_publicKey[32:]);
        require(ckHead_ != 0 || ckTail_ != 0, InvalidPublicKey());
    }

    /// @dev The address of a consensus key: keccak256(publicKey)[12:].
    /// @param _ckHead The key's first 32 bytes.
    /// @param _ckTail The key's last 8 bytes.
    /// @return The key's address.
    function ckAddr(bytes32 _ckHead, bytes8 _ckTail) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(_ckHead, _ckTail)))));
    }

    /// @dev The 40-byte message that a consensus key signs for `_data`:
    /// keccak256(0x00 ‖ data) ‖ keccak256(0x01 ‖ data)[:8]. leanSPHINCS takes only 40-byte messages.
    /// A 32-byte digest that is padded or hashed again would keep the digest's collisions.
    /// @param _data The signed data.
    /// @return The message.
    function signedMessage(bytes memory _data) internal pure returns (bytes memory) {
        return abi.encodePacked(
            keccak256(bytes.concat(hex"00", _data)), bytes8(keccak256(bytes.concat(hex"01", _data)))
        );
    }

    /// @dev Reverts unless a proof frame of the transaction proves that the key signed the message.
    /// The client has then verified the signature.
    /// @param _ckHead The key's first 32 bytes.
    /// @param _ckTail The key's last 8 bytes.
    /// @param _message The message, from `signedMessage`. As a hash it is never the zero message,
    /// which EIP-8141 reads as the transaction's own signature hash.
    function requireSigned(
        bytes32 _ckHead,
        bytes8 _ckTail,
        bytes memory _message
    )
        internal
        view
    {
        (bool success, bytes memory result) = HAS_CLAIM.staticcall(
            abi.encodePacked(
                uint256(uint160(LEANSPHINCS_VERIFIER)), _CLAIM_LENGTHS, _ckHead, _ckTail, _message
            )
        );
        require(success && bytes32(result) == bytes32(uint256(1)), SignatureNotProven());
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error InvalidPublicKey();
    error SignatureNotProven();
}
