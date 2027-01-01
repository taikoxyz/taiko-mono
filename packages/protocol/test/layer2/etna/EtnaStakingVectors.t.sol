// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";
import { LibEtnaVectorAbi } from "test/shared/etna/LibEtnaVectorAbi.sol";
import { EtnaVectorReader, LibEtnaVectors } from "test/shared/etna/LibEtnaVectors.sol";

/// @title EtnaStakingVectorsTest
/// @notice Pins the staking contract to `testdata/etna_vectors/vectors.json`.
/// @dev The vectors' keys are secp256k1 keys. The tests take their keys from `EtnaTestKeys` instead
/// and pin what holds a key to literals. Tests that compare registration messages etch the proxy at
/// the vector address.
contract EtnaStakingVectorsTest is EtnaStakingTestBase, EtnaVectorReader {
    /// @dev getConstantAddress("0167001", 10003).
    address private constant _VECTOR_IMPL = 0x0167001000000000000000000000000000010003;

    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The key numbers 1 and 2.
    bytes32 private constant _K1_HEAD =
        0x00000000000000000000000000000001076088ce46fd506d808282df3073669b;
    bytes8 private constant _K1_TAIL = 0xd86ebc0945281fe8;
    bytes32 private constant _K2_HEAD =
        0x00000000000000000000000000000002b5c7823c7f8516eb2876d9c291301d27;
    bytes8 private constant _K2_TAIL = 0x2346fd4e75d03933;

    /// @dev What a key signs to be registered by `_OWNER_AA` at the vector address.
    bytes private constant _REGISTER_MESSAGE_AA =
        hex"e8ec20c62c22fecba2d4243619d62dc4e2ed3f26afbf3a5256dd5a195685fd25cf23e6281a2ff215";

    bytes32 private constant _INCIDENT_ID = bytes32(uint256(42));
    uint256 private constant _VALID_UNTIL = 1_700_000_123;

    /// @dev The vectors' minStake, smaller than the base's `MIN_STAKE`.
    uint256 private constant _MIN_STAKE = 1_000_000 ether;

    address private constant _OWNER_AA = 0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa;

    // ---------------------------------------------------------------
    // Registration message
    // ---------------------------------------------------------------

    function test_registerMessage_MatchesAtTheVectorAddress() external {
        string memory j = LibEtnaVectors.load();
        _etchVectorStaking(j);
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("EtnaStaking"),
                keccak256("1"),
                block.chainid,
                address(staking)
            )
        );

        uint256 n = LibEtnaVectors.lengthAt(j, ".register_digests");
        assertEq(n, 12, "cases");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".register_digests", i);
            string memory name = _string(j, p, "name");
            assertEq(_uint(j, p, "l2_chain_id"), block.chainid, name);
            assertEq(_address(j, p, "staking"), address(staking), name);
            assertEq(_bytes32(j, p, "domain_separator"), domainSeparator, name);
            bytes32 structHash = keccak256(
                abi.encode(keccak256("Register(address owner)"), _address(j, p, "owner"))
            );
            assertEq(_bytes32(j, p, "struct_hash"), structHash, name);
            bytes memory data = abi.encodePacked(hex"1901", domainSeparator, structHash);
            assertEq(keccak256(data), _bytes32(j, p, "digest"), name);
            assertEq(
                staking.registerMessage(_address(j, p, "owner")),
                abi.encodePacked(
                    keccak256(bytes.concat(hex"00", data)),
                    bytes8(keccak256(bytes.concat(hex"01", data)))
                ),
                name
            );
        }
        assertEq(staking.registerMessage(_OWNER_AA), _REGISTER_MESSAGE_AA, "owner 0xaa");
    }

    // ---------------------------------------------------------------
    // Storage layout
    // ---------------------------------------------------------------

    /// @dev K11 to K15 take seats 0-4 and K1 seat 5, the state the vector words describe.
    function test_stakingLayout_SlotsAndWordsMatchContractStorage() external {
        string memory j = LibEtnaVectors.load();
        string memory s = ".staking_layout.";
        _etchVectorStaking(j);
        assertEq(_string(j, s, "namespace"), "taiko.etna.staking", "namespace");
        assertEq(_bytes32(j, s, "base"), _erc7201("taiko.etna.staking"), "base");
        assertEq(_bytes32(j, s, "base"), T, "T");
        assertEq(_bytes32(j, s, "snapshot_height_slot"), T, "snapshotHeight at T");
        assertEq(uint256(_bytes32(j, s, "snapshot_total_stake_slot")), uint256(T) + 1, "T + 1");
        assertEq(uint256(_bytes32(j, s, "key_seat_slot")), uint256(T) + 2, "T + 2");
        assertEq(_bytes32(j, s, "implementation_slot"), _IMPLEMENTATION_SLOT, "EIP-1967 slot");
        assertEq(
            vm.load(address(staking), _IMPLEMENTATION_SLOT),
            bytes32(uint256(uint160(_VECTOR_IMPL))),
            "the proxy's implementation"
        );
        assertEq(_uint(j, s, "no_exit"), staking.NO_EXIT(), "no exit");

        _assertRecordSlots(j, s);
        _assertKeySeatWords(j, s);

        for (uint256 k; k < 5; ++k) {
            _assertSeatOfBond(_register(11 + k, Bob, _MIN_STAKE), true, uint8(k), "seat k");
        }
        uint256 k1 = _register(1, Bob, _MIN_STAKE);
        _assertSeatOfBond(k1, true, 5, "K1 takes seat 5");

        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(1)), _bytes32(j, s, "key_seat_words[0].word"));
        assertEq(_uint(j, s, "key_seat_words[0].seat"), 5, "the K1 word names seat 5");
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(2)), 0, "K2 is unused");
        for (uint256 k; k < 5; ++k) {
            assertEq(
                _keySeatWord(EtnaTestKeys.ckAddr(11 + k)), bytes32((k << 8) | 1), "holds seat k"
            );
        }

        _blockStart(0, 0);
        assertEq(uint256(vm.load(address(staking), T)), block.number, "snapshotHeight");
        assertEq(
            uint256(vm.load(address(staking), bytes32(uint256(T) + 1))),
            6 * _MIN_STAKE,
            "snapshotTotalStake"
        );
        string memory seat5 = string.concat(s, "record_slots[1].");
        assertEq(_uint(j, seat5, "seat"), 5, "record slots of seat 5");
        assertEq(vm.load(address(staking), _bytes32(j, seat5, "word1")), _K1_HEAD, "seat 5 head");
        assertEq(
            uint256(vm.load(address(staking), _bytes32(j, seat5, "word2"))),
            0xd86ebc0945281fe8 | ((_MIN_STAKE / VP_UNIT) << 64),
            "seat 5 tail and power"
        );
        string memory seat127 = string.concat(s, "record_slots[2].");
        assertEq(vm.load(address(staking), _bytes32(j, seat127, "word1")), 0, "seat 127 empty");
        assertEq(vm.load(address(staking), _bytes32(j, seat127, "word2")), 0, "seat 127 empty");

        _requestExit(k1);
        assertEq(_keySeatWord(EtnaTestKeys.ckAddr(1)), 0, "K1 has no seat after its exit");
    }

    // ---------------------------------------------------------------
    // The block-start call
    // ---------------------------------------------------------------

    /// @dev Gas metering is paused: one deployment per case exceeds the test block gas limit.
    function test_onBlockStart_ReplaysEveryVectorCase() external {
        vm.pauseGasMetering();
        string memory j = LibEtnaVectors.load();
        string memory d = ".on_block_start.deployment.";
        assertEq(_uint(j, d, "n_max"), N_MAX, "nMax");
        assertEq(_uint(j, d, "min_stake"), _MIN_STAKE, "minStake");
        assertEq(_uint(j, d, "vp_unit"), VP_UNIT, "vpUnit");
        assertEq(_uint(j, d, "miss_limit"), MISS_LIMIT, "missLimit");
        assertEq(_uint(j, d, "miss_slash_bps"), MISS_SLASH_BPS, "missSlashBps");
        assertEq(_uint(j, d, "miss_release_limit"), MISS_RELEASE_LIMIT, "missReleaseLimit");

        string memory list = ".on_block_start.cases";
        uint256 n = LibEtnaVectors.lengthAt(j, list);
        assertEq(n, 22, "cases");
        for (uint256 i; i < n; ++i) {
            uint256 fresh = vm.snapshotState();
            uint256 mark = _freeMemory();
            _replayOnBlockStart(j, _at(list, i));
            _releaseMemory(mark);
            vm.revertToState(fresh);
        }
    }

    function test_onBlockStart_CalldataEqualsTheExtraDataRows() external {
        string memory j = LibEtnaVectors.load();
        string memory a = ".appendix_a_examples.";
        assertEq(
            _bytes(j, string.concat(a, "enc_a_10d_b."), "selector"),
            abi.encodePacked(IEtnaStaking.onBlockStart.selector),
            "selector"
        );
        assertEq(
            bytes4(keccak256(bytes(_string(j, string.concat(a, "enc_a_10d_b."), "signature")))),
            IEtnaStaking.onBlockStart.selector,
            "signature"
        );
        assertEq(
            _bytes(j, string.concat(a, "enc_a_10d_a."), "calldata"),
            abi.encodeCall(IEtnaStaking.onBlockStart, (1, 5)),
            "calldata example"
        );

        uint256 n = LibEtnaVectors.lengthAt(j, ".extra_data");
        assertEq(n, 5, "rows");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".extra_data", i);
            uint48 generation = uint48(_uint(j, p, "generation"));
            uint128 missBitmap = uint128(_uint(j, p, "miss_bitmap"));
            bytes memory data = _bytes(j, p, "on_block_start_calldata");
            assertEq(data.length, 68, "68 bytes");
            assertEq(data, abi.encodeCall(IEtnaStaking.onBlockStart, (generation, missBitmap)));

            bytes memory extraData = _bytes(j, p, "extra_data");
            assertEq(extraData.length, 29, "29 bytes");
            assertEq(uint8(extraData[0]), 0x64, "version byte");
            assertEq(_bigEndian(extraData, 1, 6), generation, "generation bytes");
            assertEq(_bigEndian(extraData, 7, 6), _uint(j, p, "anchor_number"), "anchor bytes");
            assertEq(_bigEndian(extraData, 13, 16), missBitmap, "missBitmap bytes");

            vm.roll(block.number + 1);
            vm.prank(SYSTEM_CALLER);
            (bool ok,) = address(staking).call(data);
            assertTrue(ok, "the call succeeds");
            assertEq(_lastGeneration(), generation, "generation stored");
        }
    }

    // ---------------------------------------------------------------
    // Votes and chain domains
    // ---------------------------------------------------------------

    /// @dev Gas metering is paused: each JSON read copies the whole document, and the reads come
    /// near the test block gas limit.
    function test_votes_SignBytesMatch() external {
        vm.pauseGasMetering();
        string memory j = LibEtnaVectors.load();
        string[] memory names = _voteNames(j);
        assertEq(names.length, 29, "vote cases");
        for (uint256 i; i < names.length; ++i) {
            uint256 mark = _freeMemory();
            string memory p = _at(".votes.cases", i);
            IEtnaStaking.Vote memory vote = _vectorVote(j, names, names[i]);
            bytes memory signBytes = LibCometVote.signBytes(vote, bytes(_string(j, p, "chain_id")));
            assertEq(signBytes, _bytes(j, p, "sign_bytes"), names[i]);
            _releaseMemory(mark);
        }
    }

    function test_chainDomains_Match() external view {
        string memory j = LibEtnaVectors.load();
        assertEq(staking.l1ChainId(), _uint(j, ".deployment.", "l1_chain_id"), "L1 chain");
        assertEq(staking.inbox(), _address(j, ".deployment.", "inbox"), "Inbox");
        uint256 n = LibEtnaVectors.lengthAt(j, ".chain_domains");
        assertEq(n, 5, "domains");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".chain_domains", i);
            uint256 l1ChainId = _uint(j, p, "l1_chain_id");
            uint256 l2ChainId = _uint(j, p, "l2_chain_id");
            address inbox = _address(j, p, "inbox");
            uint48 generation = uint48(_uint(j, p, "generation"));
            bytes memory preimage = abi.encode(
                bytes32("ETNA_COMET_DOMAIN_V1"), l1ChainId, l2ChainId, inbox, generation
            );
            assertEq(preimage.length, 160, "five words");
            assertEq(preimage, _bytes(j, p, "preimage"), "preimage");
            bytes32 domain = LibCometVote.chainDomain(l1ChainId, l2ChainId, inbox, generation);
            assertEq(domain, keccak256(preimage), "chainDomain");
            assertEq(domain, _bytes32(j, p, "chain_domain"), "vector domain");
            bytes memory chainId = LibCometVote.chainId(domain);
            assertEq(chainId.length, 48, "48 bytes");
            assertEq(string(chainId), _string(j, p, "chain_id"), "chain id");
        }

        n = LibEtnaVectors.lengthAt(j, ".votes.chain_ids");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".votes.chain_ids", i);
            bytes32 domain = LibCometVote.chainDomain(
                L1_CHAIN_ID,
                block.chainid,
                _address(j, p, "inbox"),
                uint48(_uint(j, p, "generation"))
            );
            assertEq(string(LibCometVote.chainId(domain)), _string(j, p, "chain_id"), "vote");
        }
    }

    // ---------------------------------------------------------------
    // Forfeiture
    // ---------------------------------------------------------------

    function test_forfeitures_RoundingAndSink() external {
        string memory j = LibEtnaVectors.load();
        uint256 n = LibEtnaVectors.lengthAt(j, ".forfeitures");
        assertEq(n, 7, "rows");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(".forfeitures", i);
            uint256 balance = _uint(j, p, "eff_stake");
            uint256 bps = _uint(j, p, "forfeit_bps");
            uint256 penalty = _uint(j, p, "penalty");
            // ceil(balance * bps / 10,000) without the product overflowing.
            assertEq(
                penalty,
                (balance / 10_000) * bps + ((balance % 10_000) * bps + 9999) / 10_000,
                "rounded up"
            );
            assertEq(_uint(j, p, "eff_stake_after"), balance - penalty, "the rest stays");

            uint256 fresh = vm.snapshotState();
            IEtnaStaking.Config memory cfg = _config();
            cfg.forfeitBps = bps;
            staking = _deploy(cfg);
            uint256 bondId = _register(0xC0A, Alice, _MIN_STAKE);
            _setEffStake(bondId, balance);
            if (balance > _MIN_STAKE) token.mint(address(staking), balance - _MIN_STAKE);

            vm.recordLogs();
            vm.prank(STAKING_OWNER);
            staking.forfeit(bondId, _INCIDENT_ID, _VALID_UNTIL);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(token.balanceOf(SLASH_SINK), penalty, "to slashSink");
            assertEq(staking.bondAt(bondId).effStake, balance - penalty, "effStake after");
            assertTrue(_forfeited(bondId), "flag");
            if (i == 0) {
                LibEtnaVectorAbi.assertEvent(
                    j,
                    "forfeited",
                    "staking",
                    LibEtnaVectorAbi.logWithTopic(logs, IEtnaStaking.Forfeited.selector)
                );
            }
            vm.revertToState(fresh);
        }
    }

    // ---------------------------------------------------------------
    // ABI
    // ---------------------------------------------------------------

    function test_vectors_StakingSelectorsEventsMatchSolidityAbi() external {
        string memory j = LibEtnaVectors.load();
        (, uint256 labelled,) = LibEtnaVectorAbi.labelCounts(j, ".governance_abi");
        assertEq(labelled, 9, "staking calls");
        (, labelled,) = LibEtnaVectorAbi.labelCounts(j, ".view_abi");
        assertEq(labelled, 5, "staking views");
        (, labelled,) = LibEtnaVectorAbi.labelCounts(j, ".governance_events");
        assertEq(labelled, 4, "staking events");

        string memory g = ".governance_abi.";
        assertEq(
            abi.encodeCall(IEtnaStaking.register, (EtnaTestKeys.publicKey(1), _MIN_STAKE)),
            hex"8e760660" hex"0000000000000000000000000000000000000000000000000000000000000040"
            hex"00000000000000000000000000000000000000000000d3c21bcecceda1000000"
            hex"0000000000000000000000000000000000000000000000000000000000000028"
            hex"00000000000000000000000000000001076088ce46fd506d808282df3073669b"
            hex"d86ebc0945281fe8000000000000000000000000000000000000000000000000",
            "register"
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "top_up"),
            "staking",
            IEtnaStaking.topUp.selector,
            abi.encodeCall(IEtnaStaking.topUp, (0, 100))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "request_exit"),
            "staking",
            IEtnaStaking.requestExit.selector,
            abi.encodeCall(IEtnaStaking.requestExit, (0))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "withdraw"),
            "staking",
            IEtnaStaking.withdraw.selector,
            abi.encodeCall(IEtnaStaking.withdraw, (0, _OWNER_AA))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "forfeit"),
            "staking",
            IEtnaStaking.forfeit.selector,
            abi.encodeCall(IEtnaStaking.forfeit, (0, _INCIDENT_ID, _VALID_UNTIL))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "set_min_stake"),
            "staking",
            IEtnaStaking.setMinStake.selector,
            abi.encodeCall(IEtnaStaking.setMinStake, (2 * _MIN_STAKE))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "set_key_allowed"),
            "staking",
            IEtnaStaking.setKeyAllowed.selector,
            abi.encodeCall(IEtnaStaking.setKeyAllowed, (_address(j, ".keys[0].", "ck_addr"), true))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(g, "on_block_start"),
            "staking",
            IEtnaStaking.onBlockStart.selector,
            abi.encodeCall(IEtnaStaking.onBlockStart, (1, 5))
        );
        string[] memory names = _voteNames(j);
        bytes memory slash = abi.encodeCall(
            IEtnaStaking.slashDoubleSign,
            (
                7,
                uint48(_uint(j, ".votes.slash_abi.", "generation")),
                _vectorVote(j, names, _string(j, ".votes.slash_abi.", "a")),
                _vectorVote(j, names, _string(j, ".votes.slash_abi.", "b"))
            )
        );
        assertEq(bytes4(slash), bytes4(0x6d7f8024), "slashDoubleSign selector");
        // The hash of what `cast calldata` gives for the same arguments.
        assertEq(
            keccak256(slash),
            0x0e3ec065e9f25d2262706b1125007c792f5540119b681bf2f0206ed6e34bbd5a,
            "slashDoubleSign"
        );

        string memory v = ".view_abi.";
        address a1 = _address(j, ".keys[0].", "ck_addr");
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(v, "bond_for_key"),
            "staking",
            IEtnaStaking.bondForKey.selector,
            abi.encodeCall(IEtnaStaking.bondForKey, (a1))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(v, "bond_in_seat"),
            "staking",
            IEtnaStaking.bondInSeat.selector,
            abi.encodeCall(IEtnaStaking.bondInSeat, (0))
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(v, "snapshot"),
            "staking",
            IEtnaStaking.snapshot.selector,
            abi.encodeCall(IEtnaStaking.snapshot, ())
        );
        assertEq(
            abi.encodeCall(IEtnaStaking.registerMessage, (_OWNER_AA)),
            hex"1cdbeeee000000000000000000000000aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "registerMessage"
        );
        LibEtnaVectorAbi.assertCall(
            j,
            string.concat(v, "min_stake"),
            "staking",
            IEtnaStaking.minStake.selector,
            abi.encodeCall(IEtnaStaking.minStake, ())
        );

        vm.recordLogs();
        emit IEtnaStaking.TopUpDeposited(0, 100);
        emit IEtnaStaking.Forfeited(0, _INCIDENT_ID, 100, 10);
        emit IEtnaStaking.MinStakeUpdated(2 * _MIN_STAKE);
        emit IEtnaStaking.KeyAllowedSet(a1, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        LibEtnaVectorAbi.assertEvent(
            j,
            "top_up_deposited",
            "staking",
            LibEtnaVectorAbi.logWithTopic(logs, IEtnaStaking.TopUpDeposited.selector)
        );
        LibEtnaVectorAbi.assertEvent(
            j,
            "forfeited",
            "staking",
            LibEtnaVectorAbi.logWithTopic(logs, IEtnaStaking.Forfeited.selector)
        );
        LibEtnaVectorAbi.assertEvent(
            j,
            "min_stake_updated",
            "staking",
            LibEtnaVectorAbi.logWithTopic(logs, IEtnaStaking.MinStakeUpdated.selector)
        );
        LibEtnaVectorAbi.assertEvent(
            j,
            "key_allowed_set",
            "staking",
            LibEtnaVectorAbi.logWithTopic(logs, IEtnaStaking.KeyAllowedSet.selector)
        );
    }

    /// @dev The two seats of the last snapshot are K1's seat 0 and K2's seat 2, at block 10.
    function test_views_ReturnTheVectorEncodings() external {
        string memory j = LibEtnaVectors.load();
        _etchVectorStaking(j);
        LibEtnaVectorAbi.assertViewResult(
            j, "bond_for_key", "staking", "unused_key", address(staking)
        );
        LibEtnaVectorAbi.assertViewResult(
            j, "bond_in_seat", "staking", "empty_seat", address(staking)
        );
        LibEtnaVectorAbi.assertViewResult(j, "snapshot", "staking", "empty", address(staking));
        LibEtnaVectorAbi.assertViewResult(j, "min_stake", "staking", "deployment", address(staking));
        assertEq(
            _view(abi.encodeCall(IEtnaStaking.registerMessage, (_OWNER_AA))),
            bytes.concat(
                bytes32(uint256(0x20)), bytes32(uint256(40)), _REGISTER_MESSAGE_AA, new bytes(24)
            ),
            "register_message"
        );
        uint256 fresh = vm.snapshotState();

        _register(1, _OWNER_AA, _MIN_STAKE);
        assertEq(
            _view(abi.encodeCall(IEtnaStaking.bondForKey, (EtnaTestKeys.ckAddr(1)))),
            _bytes(j, ".view_abi.bond_for_key.", "results[0].data"),
            "bond_for_key: bond_0"
        );
        LibEtnaVectorAbi.assertViewResult(j, "bond_in_seat", "staking", "bond_0", address(staking));
        vm.revertToState(fresh);

        _register(1, Bob, _MIN_STAKE);
        _register(3, Bob, _MIN_STAKE);
        _register(2, Bob, _MIN_STAKE);
        _requestExit(1);
        _setEffStake(0, 100_000 * VP_UNIT);
        _setEffStake(2, 250_000 * VP_UNIT);
        vm.roll(10);
        vm.prank(SYSTEM_CALLER);
        staking.onBlockStart(0, 0);
        assertEq(
            _view(abi.encodeCall(IEtnaStaking.snapshot, ())),
            bytes.concat(
                abi.encode(10, 350_000 * VP_UNIT, 0x60, 2),
                abi.encode(0, _K1_HEAD, _K1_TAIL, 100_000),
                abi.encode(2, _K2_HEAD, _K2_TAIL, 250_000)
            ),
            "snapshot: two_seats"
        );
    }

    // ---------------------------------------------------------------
    // Helpers: deployment
    // ---------------------------------------------------------------

    /// @dev The vectors' minStake, `setUp`'s deployment included.
    function _minStake() internal pure override returns (uint256) {
        return _MIN_STAKE;
    }

    /// @dev Etches the implementation and a proxy at the vector addresses and makes it `staking`.
    /// The token stays this suite's stand-in: no vector binds the token address.
    function _etchVectorStaking(string memory _j) private {
        string memory d = ".deployment.";
        assertEq(_uint(_j, d, "l2_chain_id"), block.chainid, "L2 chain");
        assertEq(_uint(_j, d, "l1_chain_id"), L1_CHAIN_ID, "L1 chain");
        assertEq(_address(_j, d, "inbox"), INBOX, "Inbox");
        assertEq(_uint(_j, d, "min_stake"), _MIN_STAKE, "minStake");
        assertEq(_uint(_j, d, "vp_unit"), VP_UNIT, "vpUnit");
        assertEq(_uint(_j, d, "n_max"), N_MAX, "nMax");
        assertEq(_uint(_j, d, "miss_limit"), MISS_LIMIT, "missLimit");
        assertEq(_uint(_j, d, "miss_slash_bps"), MISS_SLASH_BPS, "missSlashBps");
        assertEq(_uint(_j, d, "miss_release_limit"), MISS_RELEASE_LIMIT, "missReleaseLimit");
        assertEq(_uint(_j, d, "slash_bounty_bps"), SLASH_BOUNTY_BPS, "slashBountyBps");
        assertEq(_uint(_j, d, "forfeit_bps"), FORFEIT_BPS, "forfeitBps");
        assertEq(_uint(_j, d, "withdrawal_delay"), WITHDRAWAL_DELAY, "withdrawalDelay");

        address at = _address(_j, d, "staking");
        EtnaStaking impl = new EtnaStaking(_config());
        vm.etch(_VECTOR_IMPL, address(impl).code);
        vm.etch(at, address(new ERC1967Proxy(address(impl), "")).code);
        vm.store(at, _IMPLEMENTATION_SLOT, bytes32(uint256(uint160(_VECTOR_IMPL))));
        EtnaStaking(at).init(STAKING_OWNER, _MIN_STAKE);
        staking = EtnaStaking(at);
        assertEq(staking.owner(), STAKING_OWNER, "owner");
    }

    /// @dev Returns what the call `_data` to the staking contract returns.
    function _view(bytes memory _data) private view returns (bytes memory result_) {
        bool ok;
        (ok, result_) = address(staking).staticcall(_data);
        assertTrue(ok, "the view succeeds");
    }

    /// @dev Plants `_effStake` in word 3 of the bond record at keccak256(abi.encode(id, T + 260)).
    function _setEffStake(uint256 _bondId, uint256 _effStake) private {
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(_bondId, uint256(T) + 260))) + 3);
        vm.store(address(staking), slot, bytes32(_effStake));
    }

    // ---------------------------------------------------------------
    // Helpers: layout
    // ---------------------------------------------------------------

    /// @dev Record s sits at T + 3 + 2s (head) and T + 4 + 2s (tail and power).
    function _assertRecordSlots(string memory _j, string memory _s) private view {
        string memory records = string.concat(_s, "record_slots");
        uint256 n = LibEtnaVectors.lengthAt(_j, records);
        assertEq(n, 3, "record slot items");
        for (uint256 i; i < n; ++i) {
            string memory p = _at(records, i);
            uint256 seat = _uint(_j, p, "seat");
            assertEq(uint256(_bytes32(_j, p, "word1")), uint256(T) + 3 + 2 * seat, "word 1");
            assertEq(uint256(_bytes32(_j, p, "word2")), uint256(T) + 4 + 2 * seat, "word 2");
        }
    }

    /// @dev A word holds a seat only when bits 0-7 are 1, bits 8-15 are below 128 and higher bits
    /// are 0; the file writes every other word's seat as null, never 0.
    function _assertKeySeatWords(string memory _j, string memory _s) private view {
        string memory slots = string.concat(_s, "key_seat_slots");
        for (uint256 i; i < LibEtnaVectors.lengthAt(_j, slots); ++i) {
            string memory p = _at(slots, i);
            assertEq(
                _bytes32(_j, p, "slot"),
                keccak256(abi.encode(_address(_j, p, "ck_addr"), uint256(T) + 2)),
                "key-to-seat slot"
            );
        }

        string memory words = string.concat(_s, "key_seat_words");
        uint256 n = LibEtnaVectors.lengthAt(_j, words);
        assertEq(n, 8, "key-to-seat words");
        uint256 seatless;
        for (uint256 i; i < n; ++i) {
            string memory p = _at(words, i);
            uint256 word = uint256(_bytes32(_j, p, "word"));
            uint256 seat = (word >> 8) & 0xff;
            bool holdsSeat = (word & 0xff) == 1 && seat < 128 && (word >> 16) == 0;
            if (holdsSeat) {
                assertFalse(_isNull(_j, p, "seat"), "a seat");
                assertEq(_uint(_j, p, "seat"), seat, "the seat");
            } else {
                assertTrue(_isNull(_j, p, "seat"), "no seat is null");
                ++seatless;
            }
        }
        assertEq(seatless, 5, "seatless words");
        for (uint256 i; i < 2; ++i) {
            string memory p = _at(".packed_words.staking_key_seat", i);
            assertEq(
                uint256(_bytes32(_j, p, "word")),
                _uint(_j, p, "holds_seat") | (_uint(_j, p, "seat") << 8),
                "packed key-to-seat word"
            );
        }
    }

    // ---------------------------------------------------------------
    // Helpers: block-start cases
    // ---------------------------------------------------------------

    /// @dev Prior calls may take penalties but release no seat, so the sink delta is the call's.
    function _replayOnBlockStart(string memory _j, string memory _p) private {
        string memory name = _string(_j, _p, "name");
        _deployCase(_j, _p, name);

        string memory call = string.concat(_p, "call.");
        uint256 blockNumber = _uint(_j, call, "block_number");
        string memory prior = string.concat(_p, "setup.prior_calls");
        uint256 priorCount = LibEtnaVectors.lengthAt(_j, prior);
        vm.roll(blockNumber - priorCount - 1);
        uint256 registered = _caseRegistrations(_j, _p, name);
        for (uint256 i; i < priorCount; ++i) {
            string memory c = _at(prior, i);
            vm.roll(blockNumber - priorCount + i);
            vm.prank(SYSTEM_CALLER);
            staking.onBlockStart(
                uint48(_uint(_j, c, "generation")), uint128(_uint(_j, c, "miss_bitmap"))
            );
        }
        string memory registrations = string.concat(_p, "setup.registrations");
        for (uint256 i; i < registered; ++i) {
            uint8 seat = uint8(_uint(_j, _at(registrations, i), "seat"));
            _assertSeatOfBond(i, true, seat, string.concat(name, ": no earlier release"));
        }
        uint256 sinkBefore = token.balanceOf(SLASH_SINK);

        uint48 generation = uint48(_uint(_j, call, "generation"));
        bytes memory data = _bytes(_j, call, "calldata");
        assertEq(
            data,
            abi.encodeCall(
                IEtnaStaking.onBlockStart, (generation, uint128(_uint(_j, call, "miss_bitmap")))
            ),
            name
        );
        vm.roll(blockNumber);
        vm.prank(SYSTEM_CALLER);
        (bool ok,) = address(staking).call(data);
        assertTrue(ok, name);

        _assertCaseExpect(_j, _p, registered, sinkBefore, name);
    }

    /// @dev Deploys the base's configuration and minStake with the case's overrides as `staking`.
    function _deployCase(string memory _j, string memory _p, string memory _name) private {
        IEtnaStaking.Config memory cfg = _config();
        uint256 minStake = _MIN_STAKE;
        string memory o = string.concat(_p, "overrides.");
        uint256 applied;
        if (vm.keyExistsJson(_j, string.concat(o, "n_max"))) {
            cfg.nMax = _uint(_j, o, "n_max");
            ++applied;
        }
        if (vm.keyExistsJson(_j, string.concat(o, "min_stake"))) {
            minStake = _uint(_j, o, "min_stake");
            ++applied;
        }
        if (vm.keyExistsJson(_j, string.concat(o, "vp_unit"))) {
            cfg.vpUnit = _uint(_j, o, "vp_unit");
            ++applied;
        }
        if (vm.keyExistsJson(_j, string.concat(o, "miss_limit"))) {
            cfg.missLimit = _uint(_j, o, "miss_limit");
            ++applied;
        }
        if (vm.keyExistsJson(_j, string.concat(o, "miss_slash_bps"))) {
            cfg.missSlashBps = _uint(_j, o, "miss_slash_bps");
            ++applied;
        }
        if (vm.keyExistsJson(_j, string.concat(o, "miss_release_limit"))) {
            cfg.missReleaseLimit = _uint(_j, o, "miss_release_limit");
            ++applied;
        }
        assertEq(
            LibEtnaVectors.entryCount(_j, string.concat(_p, "overrides")),
            applied,
            string.concat(_name, ": every override is a deployment parameter")
        );
        staking = _deploy(cfg, minStake);
    }

    function _caseRegistrations(
        string memory _j,
        string memory _p,
        string memory _name
    )
        private
        returns (uint256 count_)
    {
        string memory list = string.concat(_p, "setup.registrations");
        count_ = LibEtnaVectors.lengthAt(_j, list);
        for (uint256 i; i < count_; ++i) {
            string memory r = _at(list, i);
            assertEq(_uint(_j, r, "bond_id"), i, _name);
            uint256 bondId = _register(0x100 + i, Alice, _uint(_j, r, "amount"));
            assertEq(bondId, i, _name);
            _assertSeatOfBond(bondId, true, uint8(_uint(_j, r, "seat")), _name);
        }
    }

    function _assertCaseExpect(
        string memory _j,
        string memory _p,
        uint256 _registered,
        uint256 _sinkBefore,
        string memory _name
    )
        private
        view
    {
        string memory e = string.concat(_p, "expect.");
        _assertCaseMissCounts(_j, e, _name);
        _assertCaseBonds(_j, _p, e, _registered, _name);
        _assertCaseRecords(_j, e, _name);
        assertEq(token.balanceOf(SLASH_SINK) - _sinkBefore, _uint(_j, e, "penalty_total"), _name);
        assertEq(
            uint256(vm.load(address(staking), bytes32(uint256(T) + 1))),
            _uint(_j, e, "snapshot_total_stake"),
            string.concat(_name, ": snapshotTotalStake")
        );
        assertEq(
            uint256(vm.load(address(staking), T)),
            _uint(_j, e, "snapshot_height"),
            string.concat(_name, ": snapshotHeight")
        );
        assertEq(_uint(_j, e, "snapshot_height"), block.number, _name);
        assertEq(_lastGeneration(), _uint(_j, e, "last_generation"), _name);
    }

    function _assertCaseMissCounts(
        string memory _j,
        string memory _e,
        string memory _name
    )
        private
        view
    {
        uint256[128] memory expected;
        string memory list = string.concat(_e, "miss_counts");
        uint256 n = LibEtnaVectors.lengthAt(_j, list);
        for (uint256 i; i < n; ++i) {
            string memory m = _at(list, i);
            expected[_uint(_j, m, "seat")] = _uint(_j, m, "count");
        }
        for (uint256 s; s < 128; ++s) {
            assertEq(staking.missCount(uint8(s)), expected[s], string.concat(_name, ": miss count"));
        }
    }

    function _assertCaseBonds(
        string memory _j,
        string memory _p,
        string memory _e,
        uint256 _registered,
        string memory _name
    )
        private
        view
    {
        string memory stakes = string.concat(_e, "eff_stakes");
        assertEq(LibEtnaVectors.lengthAt(_j, stakes), _registered, _name);
        for (uint256 i; i < _registered; ++i) {
            string memory b = _at(stakes, i);
            uint256 bondId = _uint(_j, b, "bond_id");
            assertEq(staking.bondAt(bondId).effStake, _uint(_j, b, "eff_stake"), _name);
        }

        bool[] memory released = new bool[](_registered);
        string memory list = string.concat(_e, "released");
        for (uint256 i; i < LibEtnaVectors.lengthAt(_j, list); ++i) {
            released[LibEtnaVectors.uintAt(_j, string.concat(list, "[", vm.toString(i), "]"))] =
            true;
        }
        string memory registrations = string.concat(_p, "setup.registrations");
        for (uint256 i; i < _registered; ++i) {
            uint8 seat = uint8(_uint(_j, _at(registrations, i), "seat"));
            if (released[i]) {
                _assertSeatOfBond(i, false, 0, string.concat(_name, ": released"));
                _assertBondInSeat(seat, false, 0, string.concat(_name, ": released"));
                assertEq(staking.bondAt(i).exitHeight, NO_EXIT, "no exit is set");
            } else {
                _assertSeatOfBond(i, true, seat, string.concat(_name, ": kept"));
            }
        }
    }

    /// @dev Seat s holds key 0x100 + s. The vectors pack a power above their key's 8-bit prefix.
    function _assertCaseRecords(
        string memory _j,
        string memory _e,
        string memory _name
    )
        private
        view
    {
        bytes32[128] memory word1;
        bytes32[128] memory word2;
        string memory list = string.concat(_e, "records");
        uint256 n = LibEtnaVectors.lengthAt(_j, list);
        for (uint256 i; i < n; ++i) {
            string memory r = _at(list, i);
            uint256 seat = _uint(_j, r, "seat");
            (bytes32 ckHead, bytes8 ckTail) = EtnaTestKeys.fallbackKey(0x100 + seat);
            word1[seat] = ckHead;
            word2[seat] = bytes32(uint64(ckTail) | (uint256(_bytes32(_j, r, "word2")) >> 8) << 64);
        }
        for (uint256 s; s < 128; ++s) {
            assertEq(
                vm.load(address(staking), bytes32(uint256(T) + 3 + 2 * s)),
                word1[s],
                string.concat(_name, ": record word 1")
            );
            assertEq(
                vm.load(address(staking), bytes32(uint256(T) + 4 + 2 * s)),
                word2[s],
                string.concat(_name, ": record word 2")
            );
        }
    }

    // ---------------------------------------------------------------
    // Helpers: encodings
    // ---------------------------------------------------------------

    function _bigEndian(
        bytes memory _data,
        uint256 _offset,
        uint256 _length
    )
        private
        pure
        returns (uint256 value_)
    {
        for (uint256 i; i < _length; ++i) {
            value_ = (value_ << 8) | uint8(_data[_offset + i]);
        }
    }
}
