// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";
import { CommonTest } from "test/shared/CommonTest.sol";
import { EtnaVectorReader, LibEtnaVectors } from "test/shared/etna/LibEtnaVectors.sol";

/// @dev Exposes the library through external calls.
contract LibCometVoteHarness {
    function chainDomain(
        uint256 _l1ChainId,
        uint256 _l2ChainId,
        address _inbox,
        uint48 _generation
    )
        external
        pure
        returns (bytes32)
    {
        return LibCometVote.chainDomain(_l1ChainId, _l2ChainId, _inbox, _generation);
    }

    function chainId(bytes32 _chainDomain) external pure returns (bytes memory) {
        return LibCometVote.chainId(_chainDomain);
    }

    function checkRanges(IEtnaStaking.Vote memory _vote) external pure {
        LibCometVote.checkRanges(_vote);
    }

    function isNil(IEtnaStaking.Vote memory _vote) external pure returns (bool) {
        return LibCometVote.isNil(_vote);
    }

    function sameBlockId(
        IEtnaStaking.Vote memory _a,
        IEtnaStaking.Vote memory _b
    )
        external
        pure
        returns (bool)
    {
        return LibCometVote.sameBlockId(_a, _b);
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

contract LibCometVoteTest is CommonTest, EtnaVectorReader {
    uint256 private constant _VOTE_CASES = 29;

    uint64 private constant _TWO_POW_63 = uint64(1) << 63;

    uint32 private constant _TWO_POW_31 = uint32(1) << 31;

    /// @dev 0001-01-01T00:00:00Z, the first second of protobuf's Timestamp range.
    int64 private constant _MIN_SECONDS = -62_135_596_800;

    /// @dev 9999-12-31T23:59:59Z, the last second of that range.
    int64 private constant _MAX_SECONDS = 253_402_300_799;

    LibCometVoteHarness internal comet;

    function setUp() public virtual override {
        super.setUp();
        comet = new LibCometVoteHarness();
    }

    // ---------------------------------------------------------------
    // chainDomain and chainId
    // ---------------------------------------------------------------

    function test_chainDomain_MatchesVectors() external view {
        string memory j = LibEtnaVectors.load();
        uint256 n = LibEtnaVectors.lengthAt(j, ".chain_domains");
        assertEq(n, 5);
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".chain_domains", i);
            uint256 generation = _uint(j, p, "generation");
            assertLe(generation, type(uint48).max);
            bytes memory preimage = _bytes(j, p, "preimage");
            assertEq(bytes32(preimage), LibCometVote.DOMAIN_TAG, "preimage opens with the tag");

            bytes32 chainDomain = comet.chainDomain(
                _uint(j, p, "l1_chain_id"),
                _uint(j, p, "l2_chain_id"),
                _address(j, p, "inbox"),
                uint48(generation)
            );
            assertEq(chainDomain, _bytes32(j, p, "chain_domain"));
            assertEq(chainDomain, keccak256(preimage));
        }
    }

    function test_chainId_IsFortyEightAsciiBytes() external view {
        string memory j = LibEtnaVectors.load();
        uint256 n = LibEtnaVectors.lengthAt(j, ".chain_domains");
        assertEq(n, 5);
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".chain_domains", i);
            bytes memory id = comet.chainId(_bytes32(j, p, "chain_domain"));
            assertEq(id.length, 48, "length");
            assertEq(string(id), _string(j, p, "chain_id"));
            assertEq(bytes5(id), bytes5("etna-"), "prefix");
            for (uint256 k = 5; k < 48; ++k) {
                assertLt(_base64UrlIndex(id[k]), 64, "base64url alphabet");
            }
            // 43 characters carry 258 bits; the last two are zero padding (RFC 4648 3.5).
            assertEq(_base64UrlIndex(id[47]) % 4, 0, "canonical pad bits");
        }

        n = LibEtnaVectors.lengthAt(j, ".votes.chain_ids");
        assertEq(n, 4);
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".votes.chain_ids", i);
            bytes memory id = comet.chainId(
                comet.chainDomain(
                    _uint(j, ".deployment.", "l1_chain_id"),
                    _uint(j, ".deployment.", "l2_chain_id"),
                    _address(j, p, "inbox"),
                    uint48(_uint(j, p, "generation"))
                )
            );
            assertEq(string(id), _string(j, p, "chain_id"));
        }
    }

    // ---------------------------------------------------------------
    // signBytes
    // ---------------------------------------------------------------

    /// @dev The vector sign bytes are what stock CometBFT v0.40.1 signed.
    function test_signBytes_MatchesCometBftForEveryVoteVector() external view {
        string memory j = LibEtnaVectors.load();
        uint256 n = LibEtnaVectors.lengthAt(j, ".votes.cases");
        assertEq(n, _VOTE_CASES);
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".votes.cases", i);
            IEtnaStaking.Vote memory vote = _vectorVote(j, p);
            bytes memory id = _derivedChainId(j, p, vote.generation);
            assertEq(comet.signBytes(vote, id), _bytes(j, p, "sign_bytes"), _string(j, p, "name"));
        }
    }

    function test_signBytes_OmitsRoundZeroAndNilBlockId() external view {
        string memory j = LibEtnaVectors.load();

        bytes memory a = _signBytesOf(j, "precommit_a");
        assertEq(uint8(a[_afterHeight(a)]), 0x22, "precommit_a: block id follows the height");
        assertEq(_topLevelTags(a), hex"0811222a32", "precommit_a tags");

        bytes memory nil = _signBytesOf(j, "precommit_nil");
        assertEq(uint8(nil[_afterHeight(nil)]), 0x2a, "precommit_nil: timestamp follows height");
        assertEq(_topLevelTags(nil), hex"08112a32", "precommit_nil tags");

        bytes memory r1 = _signBytesOf(j, "prevote_a_r1");
        assertEq(uint8(r1[_afterHeight(r1)]), 0x19, "prevote_a_r1: round follows the height");
        assertEq(_topLevelTags(r1), hex"081119222a32", "prevote_a_r1 tags");
    }

    function test_signBytes_WritesEmptyPartSetHeaderAndZeroTimestamp() external view {
        string memory j = LibEtnaVectors.load();

        string memory p = _caseNamed(j, "hash_only_block_id");
        bytes memory sb = _signBytesOf(j, "hash_only_block_id");
        assertEq(
            _fieldPayload(sb, 0x22),
            bytes.concat(hex"0a20", _bytes32(j, p, "vote.blockHash"), hex"1200"),
            "hash only"
        );

        p = _caseNamed(j, "partial_block_id");
        sb = _signBytesOf(j, "partial_block_id");
        assertEq(
            _fieldPayload(sb, 0x22),
            bytes.concat(hex"122408011220", _bytes32(j, p, "vote.partsHash")),
            "partial"
        );

        sb = _signBytesOf(j, "zero_timestamp");
        assertEq(_fieldPayload(sb, 0x2a), "", "zero timestamp");
        assertEq(_topLevelTags(sb), hex"0811222a32", "zero timestamp tags");
    }

    /// @dev The nil vote under 104- and 105-byte chain ids crosses from `7f` to `80 01`.
    function test_signBytes_LengthPrefixTakesTwoBytesAbove127() external view {
        string memory j = LibEtnaVectors.load();

        bytes memory max = _signBytesOf(j, "max_values");
        assertEq(max.length, 2 + 163, "max_values length");
        assertEq(uint8(max[0]), 0xa3, "low seven bits with the continuation bit");
        assertEq(uint8(max[1]), 0x01, "high bits");

        bytes memory nil = _signBytesOf(j, "precommit_nil");
        assertEq(nil.length, 1 + 71, "precommit_nil length");
        assertEq(uint8(nil[0]), 71);

        IEtnaStaking.Vote memory vote = _vectorVote(j, _caseNamed(j, "precommit_nil"));
        bytes memory sb = comet.signBytes(vote, new bytes(104));
        assertEq(sb.length, 1 + 127);
        assertEq(uint8(sb[0]), 0x7f);
        sb = comet.signBytes(vote, new bytes(105));
        assertEq(sb.length, 2 + 128);
        assertEq(uint8(sb[0]), 0x80);
        assertEq(uint8(sb[1]), 0x01);
    }

    function test_signatures_RecoverToVectorSigner() external view {
        string memory j = LibEtnaVectors.load();
        address signer = _address(j, ".votes.key.", "signer");
        assertEq(signer, vm.addr(_uint(j, ".votes.key.", "private_key")));
        uint256 n = LibEtnaVectors.lengthAt(j, ".votes.cases");
        assertEq(n, _VOTE_CASES);
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".votes.cases", i);
            IEtnaStaking.Vote memory vote = _vectorVote(j, p);
            bytes memory sb = comet.signBytes(vote, _derivedChainId(j, p, vote.generation));
            assertEq(
                LibEtnaKeys.recoverSigner(keccak256(sb), vote.signature),
                signer,
                _string(j, p, "name")
            );
        }
    }

    /// @dev A negative second is the uvarint of its 64-bit pattern, so it takes ten bytes.
    function test_signBytes_EncodesSecondsAsInt64Varints() external view {
        bytes memory id = comet.chainId(bytes32(0));
        IEtnaStaking.Vote memory vote = _baseVote();

        vote.timestampSeconds = uint64(_MIN_SECONDS);
        vote.timestampNanos = 0;
        _assertTimestampField(vote, id, hex"088092b8c398feffffff01", "0001-01-01T00:00:00Z");

        vote.timestampSeconds = uint64(int64(-1));
        vote.timestampNanos = 123;
        _assertTimestampField(vote, id, hex"08ffffffffffffffffff01107b", "-1 s, 123 ns");

        vote.timestampSeconds = uint64(_MAX_SECONDS);
        vote.timestampNanos = 1e9 - 1;
        _assertTimestampField(
            vote, id, hex"08ff82d1ffaf0710ff93ebdc03", "9999-12-31T23:59:59.999999999Z"
        );

        string memory j = LibEtnaVectors.load();
        assertEq(_fieldPayload(_signBytesOf(j, "min_timestamp"), 0x2a), hex"088092b8c398feffffff01");
        assertEq(
            _fieldPayload(_signBytesOf(j, "negative_timestamp"), 0x2a),
            hex"08ffffffffffffffffff01107b"
        );
        assertEq(
            _fieldPayload(_signBytesOf(j, "max_values"), 0x2a), hex"08ff82d1ffaf0710ff93ebdc03"
        );
    }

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
            _assertDecodesTo(sb, vote, id);
        }
    }

    function testFuzz_signBytes_DecodesBackToTheVote(
        IEtnaStaking.Vote memory _vote,
        bytes memory _chainId,
        uint8 _zeroMask
    )
        external
        view
    {
        _vote.voteType = uint8(bound(_vote.voteType, 1, 2));
        _vote.height = uint64(bound(_vote.height, 1, _TWO_POW_63 - 1));
        _vote.round = uint32(bound(_vote.round, 0, _TWO_POW_31 - 1));
        if (_zeroMask & 1 != 0) _vote.round = 0;
        _vote.blockHash = _zeroMask & 2 != 0
            ? bytes("")
            : abi.encodePacked(_zeroMask & 64 != 0 ? bytes32(0) : keccak256(_vote.blockHash));
        if (_zeroMask & 4 != 0) _vote.partsTotal = 0;
        _vote.partsHash = _zeroMask & 8 != 0
            ? bytes("")
            : abi.encodePacked(_zeroMask & 128 != 0 ? bytes32(0) : keccak256(_vote.partsHash));
        if (_zeroMask & 16 != 0) _vote.timestampSeconds = 0;
        if (_zeroMask & 32 != 0) _vote.timestampNanos = 0;
        // A chain id is never empty; the fuzzed tail crosses the 127-byte prefix boundary.
        _chainId = bytes.concat("etna-", _chainId);

        _assertDecodesTo(comet.signBytes(_vote, _chainId), _vote, _chainId);
    }

    // ---------------------------------------------------------------
    // checkRanges
    // ---------------------------------------------------------------

    function test_checkRanges_RejectsOutOfRange() external view {
        IEtnaStaking.Vote memory v = _baseVote();
        comet.checkRanges(v);

        v.voteType = 0;
        _assertInvalidVote(v, "voteType 0");
        v.voteType = 3;
        _assertInvalidVote(v, "voteType 3");
        v.voteType = type(uint8).max;
        _assertInvalidVote(v, "voteType 255");

        v = _baseVote();
        v.height = 0;
        _assertInvalidVote(v, "height 0");
        v.height = _TWO_POW_63;
        _assertInvalidVote(v, "height 2^63");
        v.height = type(uint64).max;
        _assertInvalidVote(v, "height 2^64 - 1");

        v = _baseVote();
        v.round = _TWO_POW_31;
        _assertInvalidVote(v, "round 2^31");
        v.round = type(uint32).max;
        _assertInvalidVote(v, "round 2^32 - 1");

        v = _baseVote();
        v.signature = new bytes(64);
        _assertInvalidVote(v, "signature 64 bytes");
        v.signature = new bytes(66);
        _assertInvalidVote(v, "signature 66 bytes");
        v.signature = "";
        _assertInvalidVote(v, "signature empty");
    }

    function test_checkRanges_RejectsInvalidHashLengths() external view {
        for (uint256 length = 31; length <= 33; length += 2) {
            IEtnaStaking.Vote memory v = _baseVote();
            v.blockHash = new bytes(length);
            _assertInvalidVote(v, "block hash length");
            v = _baseVote();
            v.partsHash = new bytes(length);
            _assertInvalidVote(v, "parts hash length");
        }
    }

    function test_checkRanges_AcceptsEveryVectorVoteAndTheBounds() external view {
        string memory j = LibEtnaVectors.load();
        uint256 n = LibEtnaVectors.lengthAt(j, ".votes.cases");
        for (uint256 i; i < n; ++i) {
            comet.checkRanges(_vectorVote(j, _at(".votes.cases", i)));
        }

        IEtnaStaking.Vote memory v = _baseVote();
        v.voteType = 1;
        comet.checkRanges(v);
        v.voteType = 2;
        v.height = 1;
        comet.checkRanges(v);
        v.height = _TWO_POW_63 - 1;
        comet.checkRanges(v);
        v = _baseVote();
        v.round = _TWO_POW_31 - 1;
        comet.checkRanges(v);
        v = _baseVote();
        v.timestampSeconds = uint64(_MIN_SECONDS);
        comet.checkRanges(v);
        v.timestampSeconds = type(uint64).max;
        comet.checkRanges(v);
        v.timestampSeconds = uint64(_MAX_SECONDS);
        comet.checkRanges(v);
        v = _baseVote();
        v.timestampNanos = 1e9 - 1;
        comet.checkRanges(v);
        v = _baseVote();
        v.blockHash = "";
        v.partsTotal = 0;
        v.partsHash = "";
        v.timestampSeconds = 0;
        v.timestampNanos = 0;
        v.generation = type(uint48).max;
        comet.checkRanges(v);
        comet.checkRanges(_maxVote());
    }

    /// @dev Appendix A encodes every int64 and int32 timestamp without a range check.
    function test_checkRanges_AcceptsAnyTimestamp() external view {
        IEtnaStaking.Vote memory v = _baseVote();
        v.timestampSeconds = uint64(uint256(int256(type(int64).max)));
        comet.checkRanges(v);
        v.timestampSeconds = uint64(1) << 63;
        comet.checkRanges(v);
        v.timestampSeconds = uint64(_MIN_SECONDS - 1);
        comet.checkRanges(v);
        v.timestampSeconds = uint64(_MAX_SECONDS + 1);
        comet.checkRanges(v);

        v = _baseVote();
        v.timestampNanos = 1e9;
        comet.checkRanges(v);
        v.timestampNanos = 2 ** 31;
        comet.checkRanges(v);
        v.timestampNanos = type(uint32).max;
        comet.checkRanges(v);
    }

    // ---------------------------------------------------------------
    // isNil and sameBlockId
    // ---------------------------------------------------------------

    function test_isNil_RequiresBothHashesAbsentAndTotalZero() external view {
        for (uint256 mask; mask < 8; ++mask) {
            IEtnaStaking.Vote memory v = _baseVote();
            v.blockHash = mask & 1 == 0 ? bytes("") : abi.encodePacked(bytes32(uint256(1)));
            v.partsTotal = mask & 2 == 0 ? 0 : 1;
            v.partsHash = mask & 4 == 0 ? bytes("") : abi.encodePacked(bytes32(uint256(1) << 255));
            assertEq(comet.isNil(v), mask == 0, vm.toString(mask));
        }

        string memory j = LibEtnaVectors.load();
        assertTrue(comet.isNil(_vectorVote(j, _caseNamed(j, "precommit_nil"))), "precommit_nil");
        assertFalse(comet.isNil(_vectorVote(j, _caseNamed(j, "partial_block_id"))), "partial");
        assertFalse(comet.isNil(_vectorVote(j, _caseNamed(j, "hash_only_block_id"))), "hash only");
    }

    function test_isNil_PresentZeroHashesAreNotNil() external view {
        IEtnaStaking.Vote memory vote;
        assertTrue(comet.isNil(vote));
        vote.blockHash = new bytes(32);
        assertFalse(comet.isNil(vote), "zero block hash is present");
        vote.blockHash = "";
        vote.partsHash = new bytes(32);
        assertFalse(comet.isNil(vote), "zero parts hash is present");
        vote.blockHash = new bytes(32);
        assertFalse(comet.isNil(vote), "both zero hashes are present");
    }

    function test_sameBlockId_DistinguishesAbsentAndPresentZeroHashes() external view {
        IEtnaStaking.Vote memory absent;
        IEtnaStaking.Vote memory present;
        present.blockHash = new bytes(32);
        assertFalse(comet.sameBlockId(absent, present), "block hash presence");
        assertFalse(comet.sameBlockId(present, absent), "block hash presence, reverse");
        assertTrue(comet.sameBlockId(present, _copy(present)), "same zero block hash");
        present.blockHash = "";
        present.partsHash = new bytes(32);
        assertFalse(comet.sameBlockId(absent, present), "parts hash presence");
        assertFalse(comet.sameBlockId(present, absent), "parts hash presence, reverse");
        assertTrue(comet.sameBlockId(present, _copy(present)), "same zero parts hash");
    }

    function test_sameBlockId_ComparesHashTotalAndPartsHash() external view {
        IEtnaStaking.Vote memory a = _baseVote();
        assertTrue(comet.sameBlockId(a, _copy(a)), "identical");

        IEtnaStaking.Vote memory b = _copy(a);
        b.blockHash = abi.encodePacked(bytes32(uint256(bytes32(a.blockHash)) ^ 1));
        assertFalse(comet.sameBlockId(a, b), "hash");
        b = _copy(a);
        b.partsTotal = a.partsTotal + 1;
        assertFalse(comet.sameBlockId(a, b), "total");
        b = _copy(a);
        b.partsHash = abi.encodePacked(bytes32(uint256(bytes32(a.partsHash)) ^ (uint256(1) << 255)));
        assertFalse(comet.sameBlockId(a, b), "parts hash");

        b = _copy(a);
        b.voteType = 1;
        b.height = a.height + 1;
        b.round = a.round + 1;
        b.timestampSeconds = a.timestampSeconds + 1;
        b.timestampNanos = a.timestampNanos + 1;
        b.generation = a.generation + 1;
        b.signature = new bytes(65);
        assertTrue(comet.sameBlockId(a, b), "only the block id counts");

        string memory j = LibEtnaVectors.load();
        IEtnaStaking.Vote memory nil = _vectorVote(j, _caseNamed(j, "precommit_nil"));
        assertTrue(comet.sameBlockId(nil, _copy(nil)), "nil, nil");
        assertFalse(comet.sameBlockId(nil, _vectorVote(j, _caseNamed(j, "partial_block_id"))));
        assertFalse(comet.sameBlockId(nil, _vectorVote(j, _caseNamed(j, "hash_only_block_id"))));
        assertFalse(comet.sameBlockId(_vectorVote(j, _caseNamed(j, "precommit_a")), nil));
    }

    // ---------------------------------------------------------------
    // Helpers: vectors
    // ---------------------------------------------------------------

    function _vectorVote(
        string memory _j,
        string memory _p
    )
        private
        pure
        returns (IEtnaStaking.Vote memory v_)
    {
        string memory q = string.concat(_p, "vote.");
        v_.voteType = uint8(_uint(_j, q, "voteType"));
        v_.height = uint64(_uint(_j, q, "height"));
        v_.round = uint32(_uint(_j, q, "round"));
        v_.blockHash = _bytes(_j, q, "blockHash");
        v_.partsTotal = uint32(_uint(_j, q, "partsTotal"));
        v_.partsHash = _bytes(_j, q, "partsHash");
        // int64 seconds as their two's-complement pattern.
        v_.timestampSeconds = uint64(_uint(_j, q, "timestampSecondsU64"));
        assertEq(
            int64(v_.timestampSeconds),
            vm.parseJsonInt(_j, string.concat(q, "timestampSeconds")),
            "signed seconds"
        );
        v_.timestampNanos = uint32(_uint(_j, q, "timestampNanos"));
        v_.generation = uint48(_uint(_j, q, "generation"));
        v_.signature = _bytes(_j, _p, "signature");
    }

    /// @dev The deployment's chain id for the `votes.chain_ids` entry the case was signed under.
    function _derivedChainId(
        string memory _j,
        string memory _p,
        uint48 _generation
    )
        private
        view
        returns (bytes memory id_)
    {
        bytes32 signedUnder = keccak256(bytes(_string(_j, _p, "chain_id")));
        uint256 n = LibEtnaVectors.lengthAt(_j, ".votes.chain_ids");
        for (uint256 i; i < n; ++i) {
            string memory c = _at(".votes.chain_ids", i);
            if (keccak256(bytes(_string(_j, c, "chain_id"))) != signedUnder) continue;
            assertEq(_uint(_j, c, "generation"), _generation, "chain id generation");
            id_ = comet.chainId(
                comet.chainDomain(
                    _uint(_j, ".deployment.", "l1_chain_id"),
                    _uint(_j, ".deployment.", "l2_chain_id"),
                    _address(_j, c, "inbox"),
                    _generation
                )
            );
            assertEq(keccak256(id_), signedUnder, "derived chain id");
            return id_;
        }
        revert("case signed under an unlisted chain id");
    }

    function _signBytesOf(
        string memory _j,
        string memory _name
    )
        private
        view
        returns (bytes memory)
    {
        string memory p = _caseNamed(_j, _name);
        IEtnaStaking.Vote memory vote = _vectorVote(_j, p);
        return comet.signBytes(vote, _derivedChainId(_j, p, vote.generation));
    }

    function _caseNamed(
        string memory _j,
        string memory _name
    )
        private
        view
        returns (string memory)
    {
        uint256 n = LibEtnaVectors.lengthAt(_j, ".votes.cases");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".votes.cases", i);
            if (keccak256(bytes(_string(_j, p, "name"))) == keccak256(bytes(_name))) return p;
        }
        revert(string.concat("no vote case named ", _name));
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

    function _maxVote() private pure returns (IEtnaStaking.Vote memory v_) {
        v_ = _baseVote();
        v_.height = _TWO_POW_63 - 1;
        v_.round = _TWO_POW_31 - 1;
        v_.partsTotal = type(uint32).max;
        v_.timestampSeconds = uint64(_MAX_SECONDS);
        v_.timestampNanos = 1e9 - 1;
        v_.generation = type(uint48).max;
    }

    /// @dev A field-by-field copy; memory struct assignment would alias.
    function _copy(IEtnaStaking.Vote memory _v) private pure returns (IEtnaStaking.Vote memory c_) {
        c_.voteType = _v.voteType;
        c_.height = _v.height;
        c_.round = _v.round;
        c_.blockHash = _v.blockHash;
        c_.partsTotal = _v.partsTotal;
        c_.partsHash = _v.partsHash;
        c_.timestampSeconds = _v.timestampSeconds;
        c_.timestampNanos = _v.timestampNanos;
        c_.generation = _v.generation;
        c_.signature = _v.signature;
    }

    function _assertTimestampField(
        IEtnaStaking.Vote memory _vote,
        bytes memory _chainId,
        bytes memory _payload,
        string memory _label
    )
        private
        view
    {
        comet.checkRanges(_vote);
        bytes memory sb = comet.signBytes(_vote, _chainId);
        assertEq(_fieldPayload(sb, 0x2a), _payload, _label);
        _assertDecodesTo(sb, _vote, _chainId);
    }

    function _assertInvalidVote(
        IEtnaStaking.Vote memory _v,
        string memory _label
    )
        private
        view
    {
        try comet.checkRanges(_v) {
            assertTrue(false, string.concat(_label, ": accepted"));
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(IEtnaStaking.InvalidVote.selector), _label);
        }
    }

    // ---------------------------------------------------------------
    // Helpers: protobuf reading (a minimal decoder independent of the library)
    // ---------------------------------------------------------------

    /// @dev The offset after `08 type` and `11 int64_le(height)`; requires a one-byte type.
    function _afterHeight(bytes memory _sb) private pure returns (uint256) {
        (, uint256 o) = _readUvarint(_sb, 0);
        require(uint8(_sb[o]) == 0x08 && uint8(_sb[o + 2]) == 0x11, "type and height lead");
        return o + 2 + 9;
    }

    function _topLevelTags(bytes memory _sb) private pure returns (bytes memory tags_) {
        (uint256 len, uint256 o) = _readUvarint(_sb, 0);
        assertEq(o + len, _sb.length, "length prefix");
        while (o < _sb.length) {
            uint8 tag = uint8(_sb[o]);
            tags_ = bytes.concat(tags_, bytes1(tag));
            o = _skipField(_sb, o);
        }
        assertEq(o, _sb.length, "fields end at the end");
    }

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

    /// @dev Decodes `_sb` as a length-prefixed `CanonicalVote` and checks it is `_v` under
    /// `_chainId`.
    function _assertDecodesTo(
        bytes memory _sb,
        IEtnaStaking.Vote memory _v,
        bytes memory _chainId
    )
        private
        pure
    {
        IEtnaStaking.Vote memory d;
        (uint256 len, uint256 o) = _readUvarint(_sb, 0);
        assertEq(o + len, _sb.length, "length prefix");
        // Bit `f` is set once field number `f` (tag >> 3) has been read.
        uint256 seen;
        bytes memory chainId;
        while (o < _sb.length) {
            uint256 field = uint8(_sb[o]) >> 3;
            assertLt(seen, 2 ** field, "fields once and in order");
            seen |= 2 ** field;
            (o, chainId) = _decodeField(_sb, o, d, chainId);
        }
        assertEq(seen & 0x60, 0x60, "timestamp (5) and chain id (6) always written");
        assertEq(d.voteType, _v.voteType, "type");
        assertEq(d.height, _v.height, "height");
        assertEq(d.round, _v.round, "round");
        assertEq(d.blockHash, _v.blockHash, "hash");
        assertEq(d.partsTotal, _v.partsTotal, "total");
        assertEq(d.partsHash, _v.partsHash, "parts hash");
        assertEq(d.timestampSeconds, _v.timestampSeconds, "seconds");
        assertEq(d.timestampNanos, _v.timestampNanos, "nanos");
        assertEq(chainId, _chainId, "chain id");
    }

    function _decodeField(
        bytes memory _sb,
        uint256 _o,
        IEtnaStaking.Vote memory _d,
        bytes memory _chainId
    )
        private
        pure
        returns (uint256 next_, bytes memory chainId_)
    {
        uint8 tag = uint8(_sb[_o]);
        chainId_ = _chainId;
        if (tag == 0x08) {
            uint256 x;
            (x, next_) = _readUvarint(_sb, _o + 1);
            assertNotEq(x, 0, "a written type is nonzero");
            _d.voteType = uint8(x);
        } else if (tag == 0x11 || tag == 0x19) {
            uint256 x = _readFixed64(_sb, _o + 1);
            next_ = _o + 9;
            assertNotEq(x, 0, "a written height or round is nonzero");
            if (tag == 0x11) _d.height = uint64(x);
            else _d.round = uint32(x);
        } else {
            bytes memory payload;
            (payload, next_) = _readBytes(_sb, _o + 1);
            if (tag == 0x22) _decodeBlockId(payload, _d);
            else if (tag == 0x2a) (_d.timestampSeconds, _d.timestampNanos) = _decodeTime(payload);
            else if (tag == 0x32) chainId_ = payload;
            else revert("unknown tag");
        }
    }

    function _decodeBlockId(bytes memory _b, IEtnaStaking.Vote memory _d) private pure {
        uint256 o;
        if (o < _b.length && uint8(_b[o]) == 0x0a) {
            bytes memory hash;
            (hash, o) = _readBytes(_b, o + 1);
            assertEq(hash.length, 32, "hash length");
            _d.blockHash = hash;
        }
        assertEq(uint8(_b[o]), 0x12, "part set header always written");
        (bytes memory psh, uint256 end) = _readBytes(_b, o + 1);
        assertEq(end, _b.length, "block id ends with the part set header");
        o = 0;
        if (o < psh.length && uint8(psh[o]) == 0x08) {
            uint256 total;
            (total, o) = _readUvarint(psh, o + 1);
            assertNotEq(total, 0, "a written total is nonzero");
            assertLe(total, type(uint32).max);
            _d.partsTotal = uint32(total);
        }
        if (o < psh.length) {
            assertEq(uint8(psh[o]), 0x12, "parts hash tag");
            bytes memory hash;
            (hash, o) = _readBytes(psh, o + 1);
            assertEq(hash.length, 32, "parts hash length");
            _d.partsHash = hash;
        }
        assertEq(o, psh.length, "part set header ends");
        assertFalse(
            _d.blockHash.length == 0 && _d.partsTotal == 0 && _d.partsHash.length == 0,
            "nil block id written"
        );
    }

    function _decodeTime(bytes memory _b) private pure returns (uint64 seconds_, uint32 nanos_) {
        uint256 o;
        uint256 x;
        if (o < _b.length && uint8(_b[o]) == 0x08) {
            (x, o) = _readUvarint(_b, o + 1);
            assertNotEq(x, 0, "written seconds are nonzero");
            seconds_ = uint64(x);
        }
        if (o < _b.length) {
            assertEq(uint8(_b[o]), 0x10, "nanos tag");
            (x, o) = _readUvarint(_b, o + 1);
            assertNotEq(x, 0, "written nanos are nonzero");
            nanos_ = uint32(x);
            assertEq(x, uint64(int64(int32(nanos_))), "nanos are a sign-extended int32");
        }
        assertEq(o, _b.length, "timestamp ends");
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

    function _readFixed64(bytes memory _b, uint256 _o) private pure returns (uint256 x_) {
        for (uint256 i; i < 8; ++i) {
            x_ |= uint256(uint8(_b[_o + i])) << (8 * i);
        }
    }

    /// @dev The index of `_c` in the RFC 4648 section 5 alphabet, or 64 if absent.
    function _base64UrlIndex(bytes1 _c) private pure returns (uint256) {
        uint8 c = uint8(_c);
        if (c >= 0x41 && c <= 0x5a) return c - 0x41; // A-Z
        if (c >= 0x61 && c <= 0x7a) return c - 0x61 + 26; // a-z
        if (c >= 0x30 && c <= 0x39) return c - 0x30 + 52; // 0-9
        if (c == 0x2d) return 62; // -
        if (c == 0x5f) return 63; // _
        return 64;
    }
}

/// @dev Checks a present 32-byte zero hash against bytes encoded independently of the library.
contract LibCometVoteZeroHashTest is CommonTest {
    bytes32 private constant _BLOCK_HASH =
        0x1111111111111111111111111111111111111111111111111111111111111111;

    function test_signBytes_PreservesPresentZeroPartsHash() external pure {
        IEtnaStaking.Vote memory vote = _vote(bytes32(0));
        bytes memory chainId = _chainId();
        assertEq(LibCometVote.signBytes(vote, chainId), _stockSignBytes(bytes32(0), chainId));
    }

    /// @dev A precommit at height 6, round 0, total 1.
    /// @param _partsHash The present, 32-byte part set hash.
    /// @return vote_ The unsigned vote.
    function _vote(bytes32 _partsHash) private pure returns (IEtnaStaking.Vote memory vote_) {
        vote_.voteType = 2;
        vote_.height = 6;
        vote_.blockHash = abi.encodePacked(_BLOCK_HASH);
        vote_.partsTotal = 1;
        vote_.partsHash = abi.encodePacked(_partsHash);
        vote_.timestampSeconds = 1_700_000_000;
    }

    /// @dev Literal stock VoteSignBytes for `_vote`; only the 48-byte chain id varies.
    /// @param _partsHash The present, 32-byte part set hash.
    /// @param _deploymentChainId The deployment's chain id.
    /// @return The independently encoded sign bytes.
    function _stockSignBytes(
        bytes32 _partsHash,
        bytes memory _deploymentChainId
    )
        private
        pure
        returns (bytes memory)
    {
        assert(_deploymentChainId.length == 48);
        return bytes.concat(
            hex"8f01080211060000000000000022480a20",
            _BLOCK_HASH,
            hex"122408011220",
            _partsHash,
            hex"2a060880e2cfaa063230",
            _deploymentChainId
        );
    }

    /// @dev The generation-zero chain id of a test deployment.
    /// @return The chain id.
    function _chainId() private pure returns (bytes memory) {
        return LibCometVote.chainId(
            LibCometVote.chainDomain(1, 167_001, 0x1111111111111111111111111111111111111111, 0)
        );
    }
}
