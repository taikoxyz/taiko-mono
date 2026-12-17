// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";
import { LibEtnaVectorAbi } from "test/shared/etna/LibEtnaVectorAbi.sol";
import { EtnaVectorReader, LibEtnaVectors } from "test/shared/etna/LibEtnaVectors.sol";

/// @title EtnaVectorsTest
/// @notice Pins the Etna Inbox storage layout and encodings to
/// `testdata/etna_vectors/vectors.json`, the file the Etna node and guests read.
/// @dev Each test loads the file into memory (`j`); it is too large to keep in storage.
contract EtnaVectorsTest is EtnaInboxTestBase, EtnaVectorReader {
    bytes32 private constant _CONFIG_TAG = bytes32("ETNA_CONFIG_V1");

    /// @dev The X of K2, the compressed key of private key 2.
    bytes32 private constant _K2_X =
        0xc6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5;

    IEtnaInbox internal inbox;

    function setUp() public override {
        super.setUp();
        EssentialContract(inboxProxy).upgradeTo(address(inboxImpl));
        inbox = IEtnaInbox(inboxProxy);
    }

    /// @dev The layout tests plant words into an uninitialized Inbox.
    function _initializeOnSetUp() internal pure override returns (bool) {
        return false;
    }

    function test_schema_IsVersionThirteen() external view {
        assertEq(LibEtnaVectors.stringAt(LibEtnaVectors.load(), ".schema_version"), "13");
    }

    // ---------------------------------------------------------------
    // Inbox layout
    // ---------------------------------------------------------------

    function test_layout_InboxWordSlotsAreWhatTheGettersRead() external {
        string memory j = LibEtnaVectors.load();
        assertEq(_inboxSlot(j, "recovery_generation"), RECOVERY_GENERATION_SLOT);
        assertEq(_inboxSlot(j, "config_hash"), CONFIG_HASH_SLOT);
        assertEq(_inboxSlot(j, "last_checkpoint_height"), LAST_CHECKPOINT_HEIGHT_SLOT);
        assertEq(_inboxSlot(j, "last_checkpoint_hash"), LAST_CHECKPOINT_HASH_SLOT);
        assertEq(_inboxSlot(j, "genesis_block_hash"), GENESIS_BLOCK_HASH_SLOT);
        assertEq(_inboxSlot(j, "genesis_state_root"), GENESIS_STATE_ROOT_SLOT);
        assertEq(_inboxSlot(j, "fallback_keys_hash"), FALLBACK_KEYS_HASH_SLOT);
        assertEq(_inboxSlot(j, "min_total_stake"), MIN_TOTAL_STAKE_SLOT);
        assertEq(_inboxSlot(j, "max_anchor_age"), MAX_ANCHOR_AGE_SLOT);
        assertEq(_inboxSlot(j, "recovery_nonce"), RECOVERY_NONCE_SLOT);

        // All probes go in before any read, so a view reading the wrong slot sees another probe.
        _storeInbox(j, "recovery_generation", bytes32(_probe48("recovery_generation")));
        _storeInbox(j, "config_hash", _probe("config_hash"));
        _storeInbox(j, "last_checkpoint_height", bytes32(_probe48("last_checkpoint_height")));
        _storeInbox(j, "last_checkpoint_hash", _probe("last_checkpoint_hash"));
        _storeInbox(j, "genesis_block_hash", _probe("genesis_block_hash"));
        _storeInbox(j, "genesis_state_root", _probe("genesis_state_root"));
        _storeInbox(j, "fallback_keys_hash", _probe("fallback_keys_hash"));
        _storeInbox(j, "min_total_stake", _probe("min_total_stake"));
        _storeInbox(j, "max_anchor_age", bytes32(_probe48("max_anchor_age")));
        _storeInbox(j, "recovery_nonce", _probe("recovery_nonce"));

        assertEq(inbox.recoveryGeneration(), _probe48("recovery_generation"), "268");
        assertEq(inbox.configHash(), _probe("config_hash"), "269");
        assertEq(inbox.lastCheckpoint().height, _probe48("last_checkpoint_height"), "270");
        assertEq(inbox.lastCheckpoint().blockHash, _probe("last_checkpoint_hash"), "271");
        assertEq(inbox.fallbackKeysHash(), _probe("fallback_keys_hash"), "278");
        assertEq(inbox.minTotalStake(), uint256(_probe("min_total_stake")), "279 full uint256");
        assertEq(inbox.maxAnchorAge(), _probe48("max_anchor_age"), "282");
        assertEq(inbox.recoveryNonce(), uint256(_probe("recovery_nonce")), "292 full uint256");
    }

    function test_layout_InboxPackedWordsDecodeAtVectorOffsets() external view {
        string memory j = LibEtnaVectors.load();
        assertEq(_inboxSlot(j, "rules_schedule"), RULES_SCHEDULE_SLOT);
        assertEq(LibEtnaVectors.lengthAt(j, ".packed_words.inbox_293"), 2);
        for (uint256 i; i < 2; ++i) {
            string memory p = _at(".packed_words.inbox_293", i);
            _assertRulesSchedule(j, p);
        }
    }

    function test_layout_Slot272PacksStartAndL1Block() external {
        string memory j = LibEtnaVectors.load();
        assertEq(_inboxSlot(j, "genesis_packed"), GENESIS_PACKED_SLOT);
        string memory lanes = ".layout.inbox.packing.genesis_packed.";
        assertEq(_uint(j, lanes, "genesis_height.offset"), 0, "S offset");
        assertEq(_uint(j, lanes, "genesis_height.bits"), 48, "S width");
        assertEq(_uint(j, lanes, "l1_block.offset"), 48, "L1_0 offset");
        assertEq(_uint(j, lanes, "l1_block.bits"), 48, "L1_0 width");
        assertEq(LibEtnaVectors.lengthAt(j, ".packed_words.inbox_272"), 2);
        for (uint256 i; i < 2; ++i) {
            string memory p = _at(".packed_words.inbox_272", i);
            uint256 word = uint256(_bytes32(j, p, "word"));
            uint256 start = _uint(j, p, "genesis_height");
            uint256 l1Block = _uint(j, p, "l1_block");
            assertEq(word >> 96, 0, "bits from 96 up");
            assertEq(word, start | (l1Block << 48), "packing");
            _storeInbox(j, "genesis_packed", bytes32(word));
            (uint48 height,) = inbox.etnaStart();
            assertEq(height, start, "etnaStart height");
        }

        _storeInbox(j, "genesis_packed", bytes32(0));
        vm.roll(_uint(j, _at(".packed_words.inbox_272", 0), "l1_block"));
        inbox.init(_defaultInitParams());
        assertEq(
            vm.load(inboxProxy, bytes32(GENESIS_PACKED_SLOT)),
            bytes32(block.number << 48),
            "the start write: S = 0 and L1_0 = block.number"
        );
    }

    function test_layout_LandingMappingAtVectorSlots() external {
        string memory j = LibEtnaVectors.load();
        assertEq(_inboxSlot(j, "landings"), LANDINGS_SLOT);
        string memory lanes = ".layout.inbox.packing.landing_word1.";
        assertEq(_uint(j, lanes, "parent_height.offset"), 0);
        assertEq(_uint(j, lanes, "generation.offset"), 48);

        string memory landings = ".layout.inbox.landing_slots";
        assertEq(LibEtnaVectors.lengthAt(j, landings), 3);
        for (uint256 k; k < 3; ++k) {
            string memory p = _at(landings, k);
            uint256 height = _uint(j, p, "height");
            bytes32 first = _mappingSlots(j, p, height, LANDINGS_SLOT, 3);
            string memory w = _at(".packed_words.inbox_285_word1", k % 2);
            assertEq(
                uint256(_bytes32(j, w, "word")),
                _uint(j, w, "parent_height") | (_uint(j, w, "generation") << 48),
                "word 1 packing"
            );
            vm.store(inboxProxy, first, _bytes32(j, w, "word"));
            vm.store(inboxProxy, _next(first, 1), _probe(string.concat("elHash", p)));
            vm.store(inboxProxy, _next(first, 2), _probe(string.concat("cometHash", p)));

            IEtnaInbox.Landing memory landing = inbox.landings(height);
            assertEq(landing.parentHeight, _uint(j, w, "parent_height"), "parentHeight");
            assertEq(landing.generation, _uint(j, w, "generation"), "generation");
            assertEq(landing.elHash, _probe(string.concat("elHash", p)), "elHash");
            assertEq(landing.cometHash, _probe(string.concat("cometHash", p)), "cometHash");
        }
    }

    function test_layout_GenerationMappingHasFiveWords() external {
        string memory j = LibEtnaVectors.load();
        assertEq(_inboxSlot(j, "generations"), GENERATIONS_SLOT);
        string memory generations = ".layout.inbox.generation_slots";
        assertEq(LibEtnaVectors.lengthAt(j, generations), 2);
        assertEq(LibEtnaVectors.lengthAt(j, ".generation_words"), 2);
        // The start-height view requires the start, which exists whenever a generation record does.
        _storeInbox(j, "genesis_block_hash", bytes32(uint256(100)));
        for (uint256 k; k < 2; ++k) {
            string memory p = _at(generations, k);
            string memory o = _at(".generation_words", k);
            uint256 generation = _uint(j, p, "generation");
            assertEq(_uint(j, o, "generation"), generation, "generation word generation");
            bytes32 first = _mappingSlots(j, p, generation, GENERATIONS_SLOT, 5);
            vm.store(inboxProxy, first, bytes32(_uint(j, o, "start_height")));
            vm.store(inboxProxy, _next(first, 1), bytes32(_uint(j, o, "l1_block_number")));
            vm.store(inboxProxy, _next(first, 2), bytes32(_uint(j, o, "l1_timestamp")));
            vm.store(inboxProxy, _next(first, 3), _bytes32(j, o, "fallback_keys_hash"));
            vm.store(inboxProxy, _next(first, 4), bytes32(_uint(j, o, "max_anchor_age")));

            _storeInbox(j, "recovery_generation", bytes32(generation));
            assertEq(
                inbox.generationStartHeight(), _uint(j, o, "start_height"), "generationStartHeight"
            );
        }
        assertEq(
            _bytes32(j, ".generation_words[0].", "fallback_keys_hash"),
            _bytes32(j, ".fallback_keys.accepted[0].", "hash"),
            "[K1]"
        );
        assertEq(
            _bytes32(j, ".generation_words[1].", "fallback_keys_hash"),
            _bytes32(j, ".fallback_keys.accepted[1].", "hash"),
            "[K1, K2]"
        );
    }

    function test_layout_InitializationStatusSlot() external {
        string memory j = LibEtnaVectors.load();
        uint256 slot = _inboxSlot(j, "initialization_status");
        assertEq(slot, INITIALIZATION_STATUS_SLOT);
        uint256 status = _uint(j, ".layout.inbox.", "initialized_status");
        assertEq(status, 3);
        assertEq(status, EtnaInbox(inboxProxy).INITIALIZED_STATUS());

        assertFalse(inbox.isInitialized(), "zero");
        vm.store(inboxProxy, bytes32(slot), bytes32(status - 1));
        assertFalse(inbox.isInitialized(), "status - 1");
        vm.store(inboxProxy, bytes32(slot), bytes32(status));
        assertTrue(inbox.isInitialized(), "status");
    }

    function test_layout_ReservedSlotsStayZero() external {
        string memory j = LibEtnaVectors.load();
        string memory list = ".layout.inbox.reserved_slots";
        uint256[9] memory expected = [uint256(280), 281, 283, 284, 286, 287, 288, 289, 291];
        assertEq(LibEtnaVectors.lengthAt(j, list), expected.length, "reserved slot count");
        uint256[] memory reserved = new uint256[](expected.length);
        for (uint256 i; i < expected.length; ++i) {
            reserved[i] = LibEtnaVectors.uintAt(j, string.concat(list, "[", vm.toString(i), "]"));
            assertEq(reserved[i], expected[i], "reserved slot");
        }
        _assertZero(reserved, "before init");

        inbox.init(_defaultInitParams());
        _assertZero(reserved, "after init");
    }

    function test_layout_AnchorSlotsInWitnessOrder() external {
        string memory j = LibEtnaVectors.load();
        string memory anchor = ".layout.inbox.anchor_slots";
        uint256[6] memory expected = [uint256(268), 270, 271, 278, 279, 293];
        string[6] memory names = [
            "recovery_generation",
            "last_checkpoint_height",
            "last_checkpoint_hash",
            "fallback_keys_hash",
            "min_total_stake",
            "rules_schedule"
        ];
        assertEq(LibEtnaVectors.lengthAt(j, anchor), expected.length, "anchor slot count");
        uint256[6] memory slots;
        for (uint256 i; i < expected.length; ++i) {
            slots[i] = LibEtnaVectors.uintAt(j, string.concat(anchor, "[", vm.toString(i), "]"));
            assertEq(slots[i], expected[i], "anchor slot");
            assertEq(slots[i], _inboxSlot(j, names[i]), names[i]);
        }

        string memory rules = _at(".packed_words.inbox_293", 0);
        vm.store(inboxProxy, bytes32(slots[0]), bytes32(_probe48("anchor generation")));
        vm.store(inboxProxy, bytes32(slots[1]), bytes32(_probe48("anchor height")));
        vm.store(inboxProxy, bytes32(slots[2]), _probe("anchor hash"));
        vm.store(inboxProxy, bytes32(slots[3]), _probe("anchor keys hash"));
        vm.store(inboxProxy, bytes32(slots[4]), _probe("anchor min total stake"));
        vm.store(inboxProxy, bytes32(slots[5]), _bytes32(j, rules, "word"));

        assertEq(inbox.recoveryGeneration(), _probe48("anchor generation"), "generation");
        IEtnaInbox.LandedCheckpoint memory checkpoint = inbox.lastCheckpoint();
        assertEq(checkpoint.height, _probe48("anchor height"), "checkpoint height");
        assertEq(checkpoint.blockHash, _probe("anchor hash"), "checkpoint hash");
        assertEq(inbox.fallbackKeysHash(), _probe("anchor keys hash"), "fallback key hash");
        assertEq(inbox.minTotalStake(), uint256(_probe("anchor min total stake")), "minTotalStake");
        _assertRulesSchedule(j, rules);
    }

    function test_etnaStart_ReturnsTheVectorEncodingOfSlots272And273() external {
        string memory j = LibEtnaVectors.load();
        string memory v = ".view_abi.etna_start.";
        assertEq(_bytes(j, v, "selector"), abi.encodePacked(IEtnaInbox.etnaStart.selector));
        assertEq(_bytes(j, v, "calldata"), abi.encodeCall(IEtnaInbox.etnaStart, ()));
        assertEq(LibEtnaVectors.stringAt(j, string.concat(v, "returns")), "(uint48,bytes32)");

        LibEtnaVectorAbi.assertViewResult(j, "etna_start", "inbox", "not_written", inboxProxy);

        string memory written = string.concat(v, "results[0].");
        assertEq(_string(j, written, "name"), "written");
        _storeInbox(j, "genesis_packed", bytes32(_uint(j, written, "values[0]")));
        _storeInbox(j, "genesis_block_hash", _bytes32(j, written, "values[1]"));
        LibEtnaVectorAbi.assertViewResult(j, "etna_start", "inbox", "written", inboxProxy);
    }

    // ---------------------------------------------------------------
    // Config hash
    // ---------------------------------------------------------------

    /// @dev The default init params match the vector deployment's chain id, staking proxy and U.
    function test_init_StoresTheVectorConfigHash() external {
        string memory j = LibEtnaVectors.load();
        string memory p = ".config.inputs.";
        assertEq(inbox.l2ChainId(), _uint(j, p, "l2_chain_id"), "l2ChainId");
        assertEq(inbox.etnaStaking(), _address(j, p, "staking"), "staking");
        assertEq(inbox.unsettledLimit(), _uint(j, p, "unsettled_limit"), "U");

        IEtnaInbox.InitParams memory params = _defaultInitParams();
        params.minTotalStake = type(uint256).max;
        vm.recordLogs();
        inbox.init(params);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 expected = _bytes32(j, ".config.", "hash");
        assertEq(vm.load(inboxProxy, bytes32(CONFIG_HASH_SLOT)), expected, "slot 269");
        assertEq(inbox.configHash(), expected, "configHash");

        string[3] memory names = ["config_hash", "etna_staking", "unsettled_limit"];
        for (uint256 i; i < names.length; ++i) {
            LibEtnaVectorAbi.assertViewResult(j, names[i], "inbox", "deployment", inboxProxy);
        }

        string[2] memory events = ["fallback_keys_updated", "min_total_stake_updated"];
        uint256 next;
        for (uint256 i; i < logs.length && next < events.length; ++i) {
            if (logs[i].emitter != inboxProxy) continue;
            string memory e = string.concat(".governance_events.", events[next], ".");
            if (logs[i].topics[0] != _bytes32(j, e, "topic0")) continue;
            LibEtnaVectorAbi.assertEvent(j, events[next], "inbox", logs[i]);
            ++next;
        }
        assertEq(next, events.length, "the two events, in order");
    }

    // ---------------------------------------------------------------
    // Cuts, statements and landing
    // ---------------------------------------------------------------

    function test_cuts_LeavesAndCutHashes() external view {
        string memory j = LibEtnaVectors.load();
        string memory table = ".cuts.table";
        assertEq(LibEtnaVectors.lengthAt(j, table), 19);
        for (uint256 x; x < 19; ++x) {
            string memory p = _at(table, x);
            assertEq(_uint(j, p, "height"), x);
            assertEq(_bytes32(j, p, "block_hash"), _cutBlockHash(x), "blockHash");
            assertEq(_bytes32(j, p, "comet_hash"), _cutCometHash(x), "cometHash");
            bytes memory preimage = _cutLeafPreimage(x);
            assertEq(preimage.length, 96);
            assertEq(preimage, _bytes(j, p, "preimage"));
            assertEq(keccak256(preimage), _bytes32(j, p, "leaf"));
        }

        string memory cases = ".cuts.cut_hashes";
        uint256 n = LibEtnaVectors.lengthAt(j, cases);
        assertEq(n, 7);
        bool sawEmpty;
        for (uint256 c; c < n; ++c) {
            sawEmpty = _assertCutHash(j, _at(cases, c)) || sawEmpty;
        }
        assertTrue(sawEmpty, "an empty leaf list");
    }

    function test_landAbi_SelectorAndCalldata() external view {
        string memory j = LibEtnaVectors.load();
        string memory a = ".land_abi.";
        string memory signature = LibEtnaVectors.stringAt(j, string.concat(a, "signature"));
        assertEq(
            signature, "land((uint256,uint256,bytes32,bytes32,bytes32,uint256),bytes32[],bytes)"
        );
        assertEq(_bytes(j, a, "selector").length, 4);
        bytes4 selector = bytes4(_bytes(j, a, "selector"));
        assertEq(IEtnaInbox.land.selector, selector, "IEtnaInbox.land selector");
        assertEq(bytes4(keccak256(bytes(signature))), selector, "signature selector");

        assertEq(LibEtnaVectors.stringAt(j, string.concat(a, "statement")), "nonzero");
        IEtnaInbox.LandInput memory input = _landInput(j, ".land_statements[1].inputs.");
        bytes32[] memory leaves = _bytes32Array(j, a, "leaves");
        assertEq(leaves.length, input.lastHeight - input.parentHeight - 1);
        for (uint256 i; i < leaves.length; ++i) {
            assertEq(leaves[i], keccak256(_cutLeafPreimage(input.parentHeight + 1 + i)));
        }
        assertEq(
            abi.encodeCall(IEtnaInbox.land, (input, leaves, _bytes(j, a, "proof"))),
            _bytes(j, a, "calldata")
        );
    }

    /// @dev Lands (0, 18] on an Inbox etched at the vector address, planted via the vector slots.
    function test_land_HashesTheGenesisStatementVector() external {
        string memory j = LibEtnaVectors.load();
        string memory s = ".land_statements[0].";
        string memory input = string.concat(s, "inputs.");
        assertEq(LibEtnaVectors.stringAt(j, string.concat(s, "name")), "genesis");
        address at = _etchVectorInbox(j, input);

        bytes32 parentHash = _bytes32(j, input, "parent_hash");
        assertEq(parentHash, bytes32(uint256(100)), "genesis hash");
        _plantVectorLanding(j, at, 0, parentHash, bytes32(0));
        _plantVectorGeneration(j, at, 0, 0);
        vm.store(at, bytes32(_inboxSlot(j, "last_checkpoint_hash")), parentHash);

        bytes32[] memory leaves = _tableLeaves(j, 0, 18);
        string memory cuts = _at(".cuts.cut_hashes", 3);
        assertEq(LibEtnaVectors.stringAt(j, string.concat(cuts, "name")), "g0_p0_h18");
        assertEq(_bytes32(j, cuts, "cut_hash"), _bytes32(j, input, "cut_hash"), "cut hash");
        assertEq(keccak256(abi.encodePacked(leaves)), _bytes32(j, cuts, "leaves_hash"), "leaves");

        IEtnaInbox.LandInput memory landInput = _landInput(j, input);
        bytes memory proof = _bytes(j, ".land_abi.", "proof");
        vm.expectCall(
            address(landVerifier),
            abi.encodeCall(IProofVerifier.verifyProof, (0, _bytes32(j, s, "hash"), proof)),
            1
        );
        vm.expectEmit(at);
        emit IEtnaInbox.Landed(0, 0, 18, _bytes32(j, input, "cut_hash"), 1);
        IEtnaInbox(at).land(landInput, leaves, proof);

        _assertVectorLanding(j, at, input, 0);
    }

    /// @dev Generation 1 starts at 6, whose record is still generation 0's.
    function test_land_HashesTheNonzeroStatementVector() external {
        string memory j = LibEtnaVectors.load();
        string memory s = ".land_statements[1].";
        string memory input = string.concat(s, "inputs.");
        assertEq(LibEtnaVectors.stringAt(j, string.concat(s, "name")), "nonzero");
        assertEq(LibEtnaVectors.stringAt(j, ".land_abi.statement"), "nonzero");
        address at = _etchVectorInbox(j, input);

        uint256 generation = _uint(j, input, "generation");
        uint256 p = _uint(j, input, "parent_height");
        bytes32 parentHash = _bytes32(j, input, "parent_hash");
        assertEq(generation, 1, "generation");
        assertEq(p, 6, "parent");
        vm.store(at, bytes32(_inboxSlot(j, "recovery_generation")), bytes32(generation));
        // The start exists whenever a generation record does: the cut model's EL hash of height 0.
        vm.store(at, bytes32(_inboxSlot(j, "genesis_block_hash")), bytes32(uint256(100)));
        _plantVectorGeneration(j, at, 1, p);
        _plantVectorLanding(j, at, 1, parentHash, _bytes32(j, input, "parent_comet_hash"));
        vm.store(at, bytes32(_inboxSlot(j, "last_checkpoint_height")), bytes32(p));
        vm.store(at, bytes32(_inboxSlot(j, "last_checkpoint_hash")), parentHash);
        assertEq(IEtnaInbox(at).generationStartHeight(), p, "the parent is the start height");
        assertEq(IEtnaInbox(at).landings(p).generation, 0, "an older generation's record");

        vm.expectCall(
            address(landVerifier),
            abi.encodeCall(
                IProofVerifier.verifyProof,
                (0, _bytes32(j, s, "hash"), _bytes(j, ".land_abi.", "proof"))
            ),
            1
        );
        vm.expectEmit(at);
        emit IEtnaInbox.Landed(p, p, 18, _bytes32(j, input, "cut_hash"), 1);
        (bool ok, bytes memory reason) = at.call(_bytes(j, ".land_abi.", "calldata"));
        assertTrue(ok, string(reason));

        _assertVectorLanding(j, at, input, p);
    }

    // ---------------------------------------------------------------
    // Fallback keys
    // ---------------------------------------------------------------

    function test_fallbackKeys_AcceptedListsHashAndEmitTheVectorEvent() external {
        string memory j = LibEtnaVectors.load();
        assertEq(
            LibEtnaVectors.tagAt(j, ".fallback_keys.tag"), FALLBACK_KEYS_TAG, "fallback key tag"
        );
        inbox.init(_defaultInitParams());
        string memory list = ".fallback_keys.accepted";
        uint256 n = LibEtnaVectors.lengthAt(j, list);
        assertEq(n, 4, "accepted lists");
        bool sawViewList;
        for (uint256 i; i < n; ++i) {
            uint256 mark = _freeMemory();
            string memory p = _at(list, i);
            string memory name = _string(j, p, "name");
            IEtnaInbox.FallbackKey[] memory keys = _vectorKeys(j, string.concat(p, "keys"));
            bytes memory preimage = abi.encode(FALLBACK_KEYS_TAG, keys);
            assertEq(preimage.length, 32 * (3 + 2 * keys.length), name);
            assertEq(preimage, _bytes(j, p, "preimage"), name);
            bytes32 hash = keccak256(preimage);
            assertEq(hash, _bytes32(j, p, "hash"), name);
            _assertSigners(j, p, keys, name);

            assertEq(_bytes32(j, p, "event.topic0"), IEtnaInbox.FallbackKeysUpdated.selector, name);
            vm.recordLogs();
            inbox.setFallbackKeys(keys);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(logs.length, 1, name);
            assertEq(logs[0].emitter, inboxProxy, name);
            assertEq(logs[0].topics.length, 2, name);
            assertEq(logs[0].topics[0], _bytes32(j, p, "event.topic0"), name);
            assertEq(logs[0].topics[1], _bytes32(j, p, "event.topic1"), name);
            assertEq(logs[0].topics[1], hash, name);
            assertEq(logs[0].data, _bytes(j, p, "event.data"), name);

            assertEq(inbox.fallbackKeysHash(), hash, name);
            assertEq(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_HASH_SLOT)), hash, name);
            assertEq(abi.encode(inbox.getFallbackKeys()), abi.encode(keys), name);

            if (keccak256(bytes(name)) == keccak256("two_keys")) {
                sawViewList = true;
                LibEtnaVectorAbi.assertViewResult(j, "get_fallback_keys", "inbox", name, inboxProxy);
                LibEtnaVectorAbi.assertViewResult(
                    j, "fallback_keys_hash", "inbox", name, inboxProxy
                );
            }
            _releaseMemory(mark);
        }
        assertTrue(sawViewList, "the view_abi list is accepted");
    }

    function test_fallbackKeys_RejectedListsRevertForTheirReason() external {
        string memory j = LibEtnaVectors.load();
        string memory list = ".fallback_keys.rejected";
        uint256 n = LibEtnaVectors.lengthAt(j, list);
        assertEq(n, 8, "rejected lists");
        bytes4[] memory errors = new bytes4[](n);
        IEtnaInbox.FallbackKey[][] memory lists = new IEtnaInbox.FallbackKey[][](n);
        uint256[3] memory counts;
        for (uint256 i; i < n; ++i) {
            string memory p = _at(list, i);
            lists[i] = _vectorKeys(j, string.concat(p, "keys"));
            bytes32 reason = keccak256(bytes(_string(j, p, "reason")));
            if (reason == keccak256("count")) {
                errors[i] = IEtnaInbox.InvalidFallbackKeys.selector;
                ++counts[0];
            } else if (reason == keccak256("order")) {
                errors[i] = IEtnaInbox.InvalidFallbackKeys.selector;
                ++counts[1];
            } else if (reason == keccak256("key")) {
                errors[i] = LibEtnaKeys.InvalidPublicKey.selector;
                ++counts[2];
            } else {
                revert(string.concat("unknown reason ", _string(j, p, "reason")));
            }
            IEtnaInbox.InitParams memory params = _defaultInitParams();
            params.fallbackKeys = lists[i];
            vm.expectRevert(errors[i]);
            inbox.init(params);
        }
        assertEq(counts[0], 2, "count");
        assertEq(counts[1], 3, "order");
        assertEq(counts[2], 3, "key");

        inbox.init(_defaultInitParams());
        for (uint256 i; i < n; ++i) {
            vm.expectRevert(errors[i]);
            inbox.setFallbackKeys(lists[i]);
        }
        assertEq(inbox.fallbackKeysHash(), DEFAULT_FALLBACK_KEYS_HASH, "the list is unchanged");
    }

    // ---------------------------------------------------------------
    // Encoding literals
    // ---------------------------------------------------------------

    /// @dev Each literal is rebuilt in Solidity and compared with the spec and the vector file.
    function test_appendixA_LiteralsReproduce() external view {
        string memory j = LibEtnaVectors.load();
        string memory a = ".appendix_a_examples.";

        _assertConfigLiterals(j, string.concat(a, "enc_a_36_a."), string.concat(a, "enc_a_36_f."));
        _assertFallbackKeyLiterals(j, a);
    }

    // ---------------------------------------------------------------
    // Helpers: layout
    // ---------------------------------------------------------------

    function _assertRulesSchedule(string memory _j, string memory _p) private pure {
        assertEq(uint256(_bytes32(_j, _p, "word")) >> 192, 0, "slot 293 high bits");
        assertEq(
            uint256(_bytes32(_j, _p, "word")),
            _uint(_j, _p, "active_rules") | _uint(_j, _p, "next_rules") << 48
                | _uint(_j, _p, "rules_time") << 96 | _uint(_j, _p, "stop_time") << 144,
            "packing"
        );
    }

    function _assertZero(uint256[] memory _slots, string memory _label) private view {
        for (uint256 i; i < _slots.length; ++i) {
            assertEq(
                vm.load(inboxProxy, bytes32(_slots[i])),
                bytes32(0),
                string.concat(_label, ": slot ", vm.toString(_slots[i]))
            );
        }
    }

    // ---------------------------------------------------------------
    // Helpers: encodings
    // ---------------------------------------------------------------

    function _assertConfigLiterals(
        string memory _j,
        string memory _accepted,
        string memory _rejected
    )
        private
        pure
    {
        address staking = 0x1111111111111111111111111111111111111111;
        assertEq(_address(_j, _accepted, "inputs.staking"), staking, "config staking");
        assertEq(_uint(_j, _accepted, "inputs.l2_chain_id"), 167_000, "config l2ChainId");
        assertEq(_uint(_j, _accepted, "inputs.unsettled_limit"), 151_200, "config U");
        bytes memory preimage = abi.encode(_CONFIG_TAG, uint256(167_000), staking, uint256(151_200));
        assertEq(preimage.length, 128, "config preimage");
        assertEq(preimage.length, _uint(_j, _accepted, "preimage_bytes"), "config preimage file");
        assertEq(preimage, _bytes(_j, _accepted, "preimage"), "config preimage bytes");
        assertEq(
            keccak256(preimage),
            0x78f4b267763e0c4b58a0606e29530287b1761bf4155630c82e79d3e1215fe3b6,
            "config literal"
        );
        assertEq(keccak256(preimage), _bytes32(_j, _accepted, "hash"), "config file");

        bytes memory dynamicTag =
            abi.encode("ETNA_CONFIG_V1", uint256(167_000), staking, uint256(151_200));
        assertEq(dynamicTag.length, 192, "dynamic config preimage");
        assertEq(dynamicTag, _bytes(_j, _rejected, "preimage"), "dynamic config file");
        assertEq(
            keccak256(dynamicTag),
            0x4a305a25878a5ab6f2d7bd36fcdd3d7a5549d0b55471d812df821723caa6383c,
            "dynamic config literal"
        );
        assertEq(keccak256(dynamicTag), _bytes32(_j, _rejected, "hash"), "dynamic config hash");
    }

    function _assertFallbackKeyLiterals(string memory _j, string memory _a) private view {
        IEtnaInbox.FallbackKey[] memory one = _defaultFallbackKeys();
        IEtnaInbox.FallbackKey[] memory two = new IEtnaInbox.FallbackKey[](2);
        two[0] = one[0];
        two[1] = IEtnaInbox.FallbackKey({ ckPrefix: 2, ckX: _K2_X });

        string memory p = string.concat(_a, "enc_a_36a_a.");
        bytes memory preimage = abi.encode(FALLBACK_KEYS_TAG, one);
        assertEq(preimage.length, 160, "[K1] preimage");
        assertEq(preimage, _bytes(_j, p, "preimage"), "[K1] preimage file");
        assertEq(abi.encode(_vectorKeys(_j, string.concat(p, "keys"))), abi.encode(one), "[K1]");
        assertEq(keccak256(preimage), DEFAULT_FALLBACK_KEYS_HASH, "[K1] literal");
        assertEq(keccak256(preimage), _bytes32(_j, p, "hash"), "[K1] file");

        p = string.concat(_a, "enc_a_36a_b.");
        preimage = abi.encode(FALLBACK_KEYS_TAG, two);
        assertEq(preimage.length, 224, "[K1, K2] preimage");
        assertEq(preimage, _bytes(_j, p, "preimage"), "[K1, K2] preimage file");
        assertEq(abi.encode(_vectorKeys(_j, string.concat(p, "keys"))), abi.encode(two), "[K1, K2]");
        assertEq(
            keccak256(preimage),
            0x2bc20cdc8e87ed785fc8f8012165afba944fd223ecf8973e165e41f4cddf0cea,
            "[K1, K2] literal"
        );
        assertEq(keccak256(preimage), _bytes32(_j, p, "hash"), "[K1, K2] file");

        p = string.concat(_a, "enc_a_36a_g.");
        bytes memory dynamicTag = abi.encode("ETNA_FALLBACK_KEYS_V1", one);
        assertEq(dynamicTag.length, 224, "dynamic [K1] preimage");
        assertEq(dynamicTag, _bytes(_j, p, "preimage"), "dynamic [K1] file");
        assertEq(keccak256(dynamicTag), _bytes32(_j, p, "hash"), "dynamic [K1] hash");
        assertNotEq(keccak256(dynamicTag), DEFAULT_FALLBACK_KEYS_HASH, "differs from [K1]");
    }

    function _assertSigners(
        string memory _j,
        string memory _p,
        IEtnaInbox.FallbackKey[] memory _keyList,
        string memory _name
    )
        private
        view
    {
        string memory validators = string.concat(_p, "validators");
        assertEq(LibEtnaVectors.lengthAt(_j, validators), _keyList.length, _name);
        for (uint256 k; k < _keyList.length; ++k) {
            string memory v = _at(validators, k);
            bytes32 y = LibEtnaKeys.decompress(_keyList[k].ckPrefix, _keyList[k].ckX);
            assertEq(_address(_j, v, "ck_addr"), LibEtnaKeys.ckAddr(_keyList[k].ckX, y), _name);
            assertEq(_uint(_j, v, "power"), 1, _name);
        }
    }

    /// @dev Returns whether the case's leaf list is empty.
    function _assertCutHash(
        string memory _j,
        string memory _p
    )
        private
        pure
        returns (bool empty_)
    {
        uint256 parentHeight = _uint(_j, _p, "parent_height");
        uint256 lastHeight = _uint(_j, _p, "last_height");
        bytes32[] memory leaves = new bytes32[](lastHeight - parentHeight - 1);
        bytes32[] memory listed = _bytes32Array(_j, _p, "leaves");
        assertEq(listed.length, leaves.length, "leaf count");
        for (uint256 i; i < leaves.length; ++i) {
            leaves[i] = keccak256(_cutLeafPreimage(parentHeight + 1 + i));
            assertEq(leaves[i], listed[i], "leaf");
        }
        bytes32 leavesHash = keccak256(abi.encodePacked(leaves));
        assertEq(leavesHash, _bytes32(_j, _p, "leaves_hash"), "leavesHash");
        empty_ = leaves.length == 0;
        if (empty_) assertEq(leavesHash, keccak256(""), "empty list");
        bytes memory preimage = abi.encode(
            bytes32("ETNA_LAND_CUTS_V1"),
            _uint(_j, _p, "generation"),
            parentHeight,
            lastHeight,
            leavesHash
        );
        assertEq(preimage, _bytes(_j, _p, "preimage"), "cut hash preimage");
        assertEq(keccak256(preimage), _bytes32(_j, _p, "cut_hash"), "cutHash");
    }

    function _cutLeafPreimage(uint256 _x) private pure returns (bytes memory) {
        return abi.encode(_x, _cutBlockHash(_x), _cutCometHash(_x));
    }

    function _tableLeaves(
        string memory _j,
        uint256 _p,
        uint256 _h
    )
        private
        pure
        returns (bytes32[] memory leaves_)
    {
        leaves_ = new bytes32[](_h - _p - 1);
        for (uint256 i; i < leaves_.length; ++i) {
            string memory row = _at(".cuts.table", _p + 1 + i);
            assertEq(_uint(_j, row, "height"), _p + 1 + i, "table height");
            leaves_[i] = _bytes32(_j, row, "leaf");
        }
    }

    function _cutBlockHash(uint256 _x) private pure returns (bytes32) {
        return bytes32(100 + _x);
    }

    function _cutCometHash(uint256 _x) private pure returns (bytes32) {
        return _x == 0 ? bytes32(0) : bytes32(200 + _x);
    }

    function _landInput(
        string memory _j,
        string memory _in
    )
        private
        pure
        returns (IEtnaInbox.LandInput memory)
    {
        return IEtnaInbox.LandInput({
            parentHeight: _uint(_j, _in, "parent_height"),
            lastHeight: _uint(_j, _in, "last_height"),
            lastBlockHash: _bytes32(_j, _in, "last_block_hash"),
            lastCometHash: _bytes32(_j, _in, "last_comet_hash"),
            lastStateRoot: _bytes32(_j, _in, "last_state_root"),
            l1ReferenceBlockNumber: _uint(_j, _in, "l1_reference_block_number")
        });
    }

    function _vectorKeys(
        string memory _j,
        string memory _list
    )
        private
        view
        returns (IEtnaInbox.FallbackKey[] memory keys_)
    {
        keys_ = new IEtnaInbox.FallbackKey[](LibEtnaVectors.lengthAt(_j, _list));
        for (uint256 k; k < keys_.length; ++k) {
            string memory p = _at(_list, k);
            keys_[k] = IEtnaInbox.FallbackKey({
                ckPrefix: uint8(_uint(_j, p, "ck_prefix")), ckX: _bytes32(_j, p, "ck_x")
            });
        }
    }

    // ---------------------------------------------------------------
    // Helpers: vectors and storage
    // ---------------------------------------------------------------

    /// @dev Etches an initialized `EtnaInbox` at the vector address with the statement's chain,
    /// reference block, blobs and config hash.
    function _etchVectorInbox(
        string memory _j,
        string memory _in
    )
        private
        returns (address at_)
    {
        at_ = _address(_j, ".deployment.", "inbox");
        assertEq(_address(_j, _in, "inbox"), at_, "statement inbox");
        vm.chainId(_uint(_j, _in, "l1_chain_id"));
        signalService = _deploySignalService(at_);
        IEtnaInbox.Config memory cfg = _defaultConfig();
        cfg.etnaStaking = _address(_j, ".deployment.", "staking");
        cfg.l2ChainId = uint64(_uint(_j, _in, "l2_chain_id"));
        cfg.unsettledLimit = uint64(_uint(_j, ".deployment.", "unsettled_limit"));
        vm.etch(at_, address(_newInboxImpl(cfg)).code);

        uint256 ref = _uint(_j, _in, "l1_reference_block_number");
        assertEq(ref, 19_000_000, "reference block");
        vm.roll(ref + 1);
        vm.setBlockhash(ref, _bytes32(_j, _in, "l1_reference_block_hash"));
        vm.blobhashes(_bytes32Array(_j, _in, "blob_hashes"));

        vm.store(
            at_,
            bytes32(_inboxSlot(_j, "initialization_status")),
            bytes32(_uint(_j, ".layout.inbox.", "initialized_status"))
        );
        bytes32 configHash = _bytes32(_j, _in, "config_hash");
        assertEq(configHash, _bytes32(_j, ".config.", "hash"), "config hash");
        vm.store(at_, bytes32(_inboxSlot(_j, "config_hash")), configHash);
    }

    function _plantVectorLanding(
        string memory _j,
        address _target,
        uint256 _index,
        bytes32 _el,
        bytes32 _comet
    )
        private
    {
        bytes32[] memory slots =
            _bytes32Array(_j, _at(".layout.inbox.landing_slots", _index), "slots");
        vm.store(_target, slots[1], _el);
        vm.store(_target, slots[2], _comet);
    }

    function _plantVectorGeneration(
        string memory _j,
        address _target,
        uint256 _generation,
        uint256 _startHeight
    )
        private
    {
        string memory p = _at(".layout.inbox.generation_slots", _generation);
        assertEq(_uint(_j, p, "generation"), _generation, "generation_slots generation");
        bytes32[] memory slots = _bytes32Array(_j, p, "slots");
        assertEq(slots.length, 5, "five generation words");
        vm.store(_target, slots[0], bytes32(_startHeight));
        vm.store(_target, slots[1], bytes32(uint256(18_990_000)));
        vm.store(_target, slots[2], bytes32(uint256(1_700_000_000)));
        vm.store(_target, slots[3], DEFAULT_FALLBACK_KEYS_HASH);
        vm.store(
            _target,
            slots[4],
            bytes32(_uint(_j, _at(".generation_words", _generation), "max_anchor_age"))
        );
    }

    /// @dev Checks the writes of a vector landing ending at 18 that settled on `_c`.
    function _assertVectorLanding(
        string memory _j,
        address _target,
        string memory _in,
        uint256 _c
    )
        private
        view
    {
        string memory p = _at(".layout.inbox.landing_slots", 2);
        assertEq(_uint(_j, p, "height"), 18, "landing height");
        bytes32[] memory slots = _bytes32Array(_j, p, "slots");
        bytes32 lastBlockHash = _bytes32(_j, _in, "last_block_hash");
        assertEq(
            vm.load(_target, slots[0]),
            bytes32(_c | (_uint(_j, _in, "generation") << 48)),
            "record word 1"
        );
        assertEq(vm.load(_target, slots[1]), lastBlockHash, "record EL hash");
        assertEq(
            vm.load(_target, slots[2]), _bytes32(_j, _in, "last_comet_hash"), "record Comet hash"
        );
        assertEq(
            uint256(vm.load(_target, bytes32(_inboxSlot(_j, "last_checkpoint_height")))),
            18,
            "checkpoint height"
        );
        assertEq(
            vm.load(_target, bytes32(_inboxSlot(_j, "last_checkpoint_hash"))),
            lastBlockHash,
            "checkpoint hash"
        );
        // The root-only SignalService keeps the state root and returns no hash.
        assertEq(signalService.getCheckpoint(18).blockHash, 0, "signal block hash");
        assertEq(
            signalService.getCheckpoint(18).stateRoot,
            _bytes32(_j, _in, "last_state_root"),
            "signal state root"
        );
    }

    function _inboxSlot(string memory _j, string memory _name) private pure returns (uint256) {
        return _uint(_j, ".layout.inbox.slots.", _name);
    }

    function _storeInbox(string memory _j, string memory _name, bytes32 _word) private {
        vm.store(inboxProxy, bytes32(_inboxSlot(_j, _name)), _word);
    }

    /// @dev Checks `_p`'s slots are `_count` consecutive mapping words; returns the first.
    function _mappingSlots(
        string memory _j,
        string memory _p,
        uint256 _key,
        uint256 _slot,
        uint256 _count
    )
        private
        pure
        returns (bytes32 first_)
    {
        bytes32[] memory slots = _bytes32Array(_j, _p, "slots");
        assertEq(slots.length, _count, "word count");
        first_ = keccak256(abi.encode(_key, _slot));
        for (uint256 w; w < _count; ++w) {
            assertEq(slots[w], _next(first_, w), "mapping word slot");
        }
    }

    function _next(bytes32 _slot, uint256 _offset) private pure returns (bytes32) {
        return bytes32(uint256(_slot) + _offset);
    }

    function _probe(string memory _label) private pure returns (bytes32) {
        return keccak256(abi.encode("probe", _label));
    }

    function _probe48(string memory _label) private pure returns (uint256) {
        return uint256(_probe(_label)) & type(uint48).max;
    }
}
