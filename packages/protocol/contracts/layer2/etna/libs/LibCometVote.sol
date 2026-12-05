// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEtnaStaking } from "../iface/IEtnaStaking.sol";
import { Base64 } from "solady/src/utils/Base64.sol";

/// @title LibCometVote
/// @notice The Etna CometBFT chain id and vote sign bytes, from which the staking contract checks
/// double-sign evidence (spec 3.1, 4.1, appendix A).
/// @dev A secp256k1eth vote signature is over keccak256 of the sign bytes, so `ecrecover`
/// recovers the validator's key address on L2.
/// @custom:security-contact security@taiko.xyz
library LibCometVote {
    // ---------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------

    /// @dev The domain tag of `chainDomain`.
    bytes32 internal constant DOMAIN_TAG = bytes32("ETNA_COMET_DOMAIN_V1");

    /// @dev 2^63: heights are positive int64 values below it.
    uint64 private constant _TWO_POW_63 = uint64(1) << 63;

    /// @dev 2^31: rounds are positive int32 values below it.
    uint32 private constant _TWO_POW_31 = uint32(1) << 31;

    uint256 private constant _SIGNATURE_LENGTH = 65;

    // ---------------------------------------------------------------
    // Internal functions
    // ---------------------------------------------------------------

    /// @dev The chain domain (appendix A).
    /// @param _l1ChainId The L1 chain id.
    /// @param _l2ChainId The Etna L2 chain id.
    /// @param _inbox The Etna Inbox proxy.
    /// @param _generation The recovery generation.
    /// @return The chain domain.
    function chainDomain(
        uint256 _l1ChainId,
        uint256 _l2ChainId,
        address _inbox,
        uint48 _generation
    )
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(DOMAIN_TAG, _l1ChainId, _l2ChainId, _inbox, _generation));
    }

    /// @dev The CometBFT chain id of a chain domain: "etna-" ‖ unpadded base64url (appendix A).
    /// @param _chainDomain The chain domain.
    /// @return The chain id.
    function chainId(bytes32 _chainDomain) internal pure returns (bytes memory) {
        return
            bytes.concat("etna-", bytes(Base64.encode(abi.encodePacked(_chainDomain), true, true)));
    }

    /// @dev Reverts with `InvalidVote` on an out-of-range field. The timestamp is not checked:
    /// only the key holder can have signed it. V and S are checked by `LibEtnaKeys.recoverSigner`.
    /// @param _vote The vote.
    function checkRanges(IEtnaStaking.Vote memory _vote) internal pure {
        if (
            (_vote.voteType != 1 && _vote.voteType != 2) || _vote.height == 0
                || _vote.height >= _TWO_POW_63 || _vote.round >= _TWO_POW_31
                || _vote.signature.length != _SIGNATURE_LENGTH
                || (_vote.blockHash.length != 0 && _vote.blockHash.length != 32)
                || (_vote.partsHash.length != 0 && _vote.partsHash.length != 32)
        ) {
            revert IEtnaStaking.InvalidVote();
        }
    }

    /// @dev Whether the vote is nil.
    /// @param _vote The vote.
    /// @return Whether the vote is nil.
    function isNil(IEtnaStaking.Vote memory _vote) internal pure returns (bool) {
        return _vote.blockHash.length == 0 && _vote.partsTotal == 0 && _vote.partsHash.length == 0;
    }

    /// @dev Whether two votes have the same block id.
    /// @param _a One vote.
    /// @param _b The other vote.
    /// @return Whether the block ids are equal.
    function sameBlockId(
        IEtnaStaking.Vote memory _a,
        IEtnaStaking.Vote memory _b
    )
        internal
        pure
        returns (bool)
    {
        return keccak256(_a.blockHash) == keccak256(_b.blockHash) && _a.partsTotal == _b.partsTotal
            && keccak256(_a.partsHash) == keccak256(_b.partsHash);
    }

    /// @dev The CometBFT `VoteSignBytes` of a vote: the uvarint-length-prefixed protobuf
    /// `CanonicalVote` (appendix A). A present all-zero hash is distinct from an empty one.
    /// @param _vote The vote; its generation and signature are not encoded.
    /// @param _chainId The chain id the vote is signed under, as returned by `chainId`.
    /// @return The sign bytes.
    function signBytes(
        IEtnaStaking.Vote memory _vote,
        bytes memory _chainId
    )
        internal
        pure
        returns (bytes memory)
    {
        bytes memory cv = bytes.concat(
            _varintField(0x08, _vote.voteType),
            _fixed64Field(0x11, _vote.height),
            _fixed64Field(0x19, _vote.round),
            isNil(_vote) ? bytes("") : _bytesField(0x22, _blockId(_vote)),
            _bytesField(
                0x2a,
                bytes.concat(
                    _varintField(0x08, _vote.timestampSeconds),
                    _varintField(0x10, _signExtend32(_vote.timestampNanos))
                )
            ),
            _bytesField(0x32, _chainId)
        );
        return bytes.concat(_uvarint(cv.length), cv);
    }

    // ---------------------------------------------------------------
    // Private functions
    // ---------------------------------------------------------------

    /// @dev The `CanonicalBlockID` of a non-nil vote; always carries its part set header.
    /// @param _vote The vote.
    /// @return The encoded block id.
    function _blockId(IEtnaStaking.Vote memory _vote) private pure returns (bytes memory) {
        return bytes.concat(
            _hashField(0x0a, _vote.blockHash),
            _bytesField(
                0x12,
                bytes.concat(
                    _varintField(0x08, _vote.partsTotal), _hashField(0x12, _vote.partsHash)
                )
            )
        );
    }

    /// @dev `_tag ‖ uvarint(_value)`, or nothing when `_value` is zero.
    /// @param _tag The field tag.
    /// @param _value The value.
    /// @return The encoded field.
    function _varintField(uint8 _tag, uint256 _value) private pure returns (bytes memory) {
        return _value == 0 ? bytes("") : bytes.concat(bytes1(_tag), _uvarint(_value));
    }

    /// @dev Sign-extends an int32 pattern to 64 bits, as protobuf encodes an int32.
    /// @param _value The int32's 32-bit two's-complement pattern.
    /// @return The sign-extended 64-bit pattern.
    function _signExtend32(uint32 _value) private pure returns (uint64) {
        return uint64(int64(int32(_value)));
    }

    /// @dev `_tag ‖ int64_le(_value)`, or nothing when `_value` is zero.
    /// @param _tag The field tag.
    /// @param _value The value.
    /// @return The encoded field.
    function _fixed64Field(uint8 _tag, uint64 _value) private pure returns (bytes memory) {
        if (_value == 0) return "";
        // Byte-swap to little-endian.
        uint64 v = _value;
        v = ((v & 0xFF00FF00FF00FF00) >> 8) | ((v & 0x00FF00FF00FF00FF) << 8);
        v = ((v & 0xFFFF0000FFFF0000) >> 16) | ((v & 0x0000FFFF0000FFFF) << 16);
        v = (v >> 32) | (v << 32);
        return bytes.concat(bytes1(_tag), bytes8(v));
    }

    /// @dev `_tag ‖ len ‖ _hash`, or nothing when `_hash` is empty.
    /// @param _tag The field tag.
    /// @param _hash The hash.
    /// @return The encoded field.
    function _hashField(uint8 _tag, bytes memory _hash) private pure returns (bytes memory) {
        return _hash.length == 0 ? bytes("") : _bytesField(_tag, _hash);
    }

    /// @dev `_tag ‖ uvarint(len(_payload)) ‖ _payload`, written even when `_payload` is empty.
    /// @param _tag The field tag.
    /// @param _payload The payload.
    /// @return The encoded field.
    function _bytesField(
        uint8 _tag,
        bytes memory _payload
    )
        private
        pure
        returns (bytes memory)
    {
        return bytes.concat(bytes1(_tag), _uvarint(_payload.length), _payload);
    }

    /// @dev The protobuf uvarint of `_value`.
    /// @param _value The value.
    /// @return out_ The encoding.
    function _uvarint(uint256 _value) private pure returns (bytes memory out_) {
        uint256 n = 1;
        for (uint256 rest = _value >> 7; rest != 0; rest >>= 7) {
            ++n;
        }
        out_ = new bytes(n);
        for (uint256 i; i < n - 1; ++i) {
            out_[i] = bytes1(uint8(_value & 0x7f) | 0x80);
            _value >>= 7;
        }
        out_[n - 1] = bytes1(uint8(_value));
    }
}
