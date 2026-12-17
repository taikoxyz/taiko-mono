// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { CommonTest } from "test/shared/CommonTest.sol";

/// @dev Exposes the library through external calls.
contract LibCometVoteHarness {
    function chainId(bytes32 _chainDomain) external pure returns (bytes memory) {
        return LibCometVote.chainId(_chainDomain);
    }

    function signBytes(
        IEtnaStaking.Vote memory _vote,
        bytes memory _chainId
    )
        external
        pure
        returns (bytes memory)
    {
        return LibCometVote.signBytes(_vote, _chainId);
    }
}

contract LibCometVoteTest is CommonTest {
    LibCometVoteHarness internal comet;

    function setUp() public virtual override {
        super.setUp();
        comet = new LibCometVoteHarness();
    }

    // ---------------------------------------------------------------
    // signBytes
    // ---------------------------------------------------------------

    /// @dev Nanos are sign-extended to 64 bits: a pattern of 2^31 or more takes ten bytes.
    function test_signBytes_SignExtendsNegativeNanos() external view {
        bytes memory id = comet.chainId(bytes32(0));
        IEtnaStaking.Vote memory vote = _baseVote();
        vote.timestampSeconds = 0;

        uint32[4] memory nanos = [type(uint32).max, 2 ** 31, 1e9, 2 ** 31 - 1];
        bytes[4] memory fields = [
            bytes(hex"2a0b10ffffffffffffffffff01"),
            hex"2a0b1080808080f8ffffffff01",
            hex"2a06108094ebdc03",
            hex"2a0610ffffffff07"
        ];
        for (uint256 i; i < 4; ++i) {
            vote.timestampNanos = nanos[i];
            bytes memory sb = comet.signBytes(vote, id);
            bytes memory payload = _fieldPayload(sb, 0x2a);
            assertEq(
                bytes.concat(hex"2a", bytes1(uint8(payload.length)), payload),
                fields[i],
                vm.toString(nanos[i])
            );
        }
    }

    // ---------------------------------------------------------------
    // Helpers: votes
    // ---------------------------------------------------------------

    /// @dev An in-range precommit with every field nonzero.
    function _baseVote() private pure returns (IEtnaStaking.Vote memory v_) {
        v_.voteType = 2;
        v_.height = 1000;
        v_.round = 3;
        v_.blockHash = abi.encodePacked(keccak256("block"));
        v_.partsTotal = 7;
        v_.partsHash = abi.encodePacked(keccak256("parts"));
        v_.timestampSeconds = 1_700_000_000;
        v_.timestampNanos = 123;
        v_.generation = 1;
        v_.signature = new bytes(65);
    }

    // ---------------------------------------------------------------
    // Helpers: protobuf reading (a minimal decoder independent of the library)
    // ---------------------------------------------------------------

    function _fieldPayload(bytes memory _sb, uint8 _tag) private pure returns (bytes memory) {
        (, uint256 o) = _readUvarint(_sb, 0);
        while (o < _sb.length) {
            if (uint8(_sb[o]) == _tag) {
                (bytes memory payload,) = _readBytes(_sb, o + 1);
                return payload;
            }
            o = _skipField(_sb, o);
        }
        revert("field absent");
    }

    function _skipField(bytes memory _b, uint256 _o) private pure returns (uint256) {
        uint8 wireType = uint8(_b[_o]) & 7;
        if (wireType == 0) {
            (, _o) = _readUvarint(_b, _o + 1);
            return _o;
        }
        if (wireType == 1) return _o + 9;
        require(wireType == 2, "unexpected wire type");
        (, _o) = _readBytes(_b, _o + 1);
        return _o;
    }

    function _readUvarint(
        bytes memory _b,
        uint256 _o
    )
        private
        pure
        returns (uint256 x_, uint256 next_)
    {
        for (uint256 shift;; shift += 7) {
            require(shift < 70, "uvarint too long");
            uint8 c = uint8(_b[_o++]);
            x_ |= uint256(c & 0x7f) << shift;
            if (c & 0x80 == 0) {
                require(c != 0 || shift == 0, "uvarint not minimal");
                return (x_, _o);
            }
        }
    }

    function _readBytes(
        bytes memory _b,
        uint256 _o
    )
        private
        pure
        returns (bytes memory out_, uint256 next_)
    {
        uint256 len;
        (len, _o) = _readUvarint(_b, _o);
        require(_o + len <= _b.length, "length past the end");
        out_ = new bytes(len);
        for (uint256 i; i < len; ++i) {
            out_[i] = _b[_o + i];
        }
        return (out_, _o + len);
    }
}
