// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { LibEtnaLandStatement } from "./LibEtnaLandStatement.sol";
import { MockUnzenInbox } from "./MockUnzenInbox.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { EtnaConformanceReader } from "test/shared/etna/EtnaConformanceReader.sol";

/// @title EtnaInboxReplayTest
/// @notice Replays random runs of the Lean Inbox model on the Inbox contract with the real
/// `EtnaSignalService`. It compares the verdict of every call. After an accepted one it compares
/// slots 251 to 261, the landing and generation records and the SignalService checkpoints, and fails
/// if the call wrote any other slot. A rejected call reverts, so it leaves nothing to compare.
/// @dev `testdata/etna_current_conformance/README.md` gives the format of a run and lists what the
/// test compares.
contract EtnaInboxReplayTest is EtnaInboxTestBase, EtnaConformanceReader {
    address private constant _HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;
    address private constant _GENESIS_SETTER = address(0x5AFE);
    uint256 private constant _SIGNAL_CHECKPOINTS_SLOT = 254;
    /// @dev The keys at these first indexes are valid, and so is the last key.
    uint256 private constant _VALID_KEYS = 129;

    /// @dev The number by which a run names a hash.
    mapping(bytes32 word => uint256 number) private _numbers;
    /// @dev The slots of records that a digest covers.
    mapping(bytes32 slot => bool) private _covered;
    /// @dev What the accepted calls recorded: heights, generations, and heights in the SignalService.
    uint256[] private _landed;
    uint256[] private _generations;
    uint256[] private _saved;

    MockUnzenInbox private _unzen;
    bool private _switching;
    uint256 private _minTotalStake;
    /// @dev The keys that a run names by index, 34 bytes each: a 2-byte prefix and a 32-byte X.
    /// Then the ABI encoding of the first list.
    bytes private _keyList;
    bytes private _firstKeys;

    function test_replay_EveryCallLeavesTheModelState() external {
        _unzen = new MockUnzenInbox();
        _unzen.setProposeCutoff(1);
        _forEachRun("inbox_traces.json", "etna-current-inbox-traces-1", _replay);
    }

    function _initializeOnSetUp() internal pure override returns (bool) {
        return false;
    }

    function _replay(string memory _j, string memory _p, string memory _id) private {
        _keyList = _bytes(_j, "", ".keys");
        Reader memory r = Reader(_bytes(_j, _p, "calls"), 0);
        _deployRun(r);
        for (uint256 i; r.next < r.data.length; ++i) {
            uint256 mark = _freeMemory();
            vm.roll(_next(r));
            vm.warp(_next(r));
            uint256 operation = _next(r);
            address caller = _account(_next(r));
            vm.record();
            vm.recordLogs();
            bool success = _call(r, operation, caller);

            string memory at =
                string.concat(_id, " call ", vm.toString(i), " operation ", vm.toString(operation));
            assertEq(success ? 1 : 0, _next(r), string.concat(at, ": success"));
            if (success) {
                // The upgrade is not a call of the model, and writes the implementation slot.
                if (operation != 9) _checkWrites(operation, at);
                assertEq(
                    _authorityDigest(), _next(r), string.concat(at, ": slots 251-254, 259, 260")
                );
                assertEq(_settingsDigest(), _next(r), string.concat(at, ": slots 255, 256, 261"));
                assertEq(_landingsDigest(), _next(r), string.concat(at, ": slot 257"));
                assertEq(_generationsDigest(), _next(r), string.concat(at, ": slot 258"));
                assertEq(_signalsDigest(operation), _next(r), string.concat(at, ": SignalService"));
            }
            _releaseMemory(mark);
        }
    }

    function _deployRun(Reader memory _r) private {
        _switching = _next(_r) == 1;
        IEtnaInbox.Config memory config = _defaultConfig();
        config.maxBatchBlocks = uint64(_next(_r));
        config.maxAnchorAge = _next(_r);
        if (_switching) {
            (config.unzenInbox, config.etnaForkTime, config.genesisSetter) =
                (address(_unzen), 1, _GENESIS_SETTER);
        }
        _minTotalStake = _next(_r);
        _firstKeys = _nextKeys(_r);
        _deployFreshInbox(config, _params(0, 0), _switching);
    }

    function _params(
        bytes32 _blockHash,
        bytes32 _stateRoot
    )
        private
        view
        returns (IEtnaInbox.InitParams memory)
    {
        return IEtnaInbox.InitParams({
            genesisBlockHash: _blockHash,
            genesisStateRoot: _stateRoot,
            fallbackKeys: abi.decode(_firstKeys, (IEtnaInbox.FallbackKey[])),
            minTotalStake: _minTotalStake
        });
    }

    // ---------------------------------------------------------------
    // The calls of a run
    // ---------------------------------------------------------------

    function _call(
        Reader memory _r,
        uint256 _operation,
        address _caller
    )
        private
        returns (bool success_)
    {
        if (_operation == 0) return _start(_r);
        if (_operation == 1) return _landCall(_r, _caller);
        if (_operation == 2 || _operation == 3) return _recover(_r, _caller, _operation == 3);
        if (_operation == 4) {
            return _callInbox(_caller, _words(_r, IEtnaInbox.setMinTotalStake.selector, 1));
        }
        if (_operation == 5) {
            return
                _callInbox(
                    _caller, bytes.concat(IEtnaInbox.setFallbackKeys.selector, _nextKeys(_r))
                );
        }
        if (_operation == 6) {
            return _callInbox(_caller, _words(_r, IEtnaInbox.invalidateRecoveryNonce.selector, 1));
        }
        if (_operation == 7) {
            return _callInbox(_caller, _words(_r, IEtnaInbox.scheduleRules.selector, 3));
        }
        if (_operation == 8) {
            return _callInbox(_caller, _words(_r, IEtnaInbox.scheduleStop.selector, 2));
        }
        if (_operation == 9) {
            _upgradeMaxAnchorAge(_next(_r));
            return true;
        }
        if (_operation == 10) return _forward(_r);
        assertEq(_operation, 11, "unknown operation");
        return _plant(_r);
    }

    function _start(Reader memory _r) private returns (bool success_) {
        uint256 height = _next(_r);
        bytes32 blockHash = _hash(_next(_r));
        bytes32 stateRoot = _hash(_next(_r));
        if (_switching) {
            _unzen.setCoreState(8, 7, blockHash);
            success_ = _callInbox(
                _GENESIS_SETTER, abi.encodeWithSelector(IEtnaInbox.setEtnaGenesis.selector, height)
            );
        } else {
            success_ = _callInbox(
                address(this), abi.encodeCall(IEtnaInbox.activate, (_params(blockHash, stateRoot)))
            );
        }
        if (success_) {
            _trackLanding(height);
            _trackGeneration(0);
            if (!_switching) _trackSaved(height);
        }
    }

    function _landCall(Reader memory _r, address _caller) private returns (bool success_) {
        IEtnaInbox.LandInput memory input = IEtnaInbox.LandInput({
            parentHeight: _next(_r),
            lastHeight: _next(_r),
            lastBlockHash: _hash(_next(_r)),
            lastCometHash: _hash(_next(_r)),
            lastStateRoot: _hash(_next(_r)),
            l1ReferenceBlockNumber: _next(_r)
        });
        bytes32 referenceHash = _hash(_next(_r));
        _serveL1BlockHash(input.l1ReferenceBlockNumber, referenceHash);
        bytes32[] memory blobs = new bytes32[](_next(_r));
        for (uint256 i; i < blobs.length; ++i) {
            blobs[i] = bytes32(1 << 248 | i);
        }
        vm.blobhashes(blobs);
        bytes32[] memory leaves = _nextLeaves(_r);

        // The statement comes from the model's generation and its record at p, not from the Inbox.
        LibEtnaLandStatement.Context memory context =
            LibEtnaLandStatement.Context(inboxProxy, _next(_r), _expectedConfigHash());
        IEtnaInbox.Landing memory parent;
        (parent.elHash, parent.cometHash) = (_hash(_next(_r)), _hash(_next(_r)));
        bytes memory statement = LibEtnaLandStatement.statement(
            context, input, parent, referenceHash, blobs, LibEtnaLandStatement.cutHash(leaves)
        );
        uint256 changed = _next(_r);
        if (changed < 15) statement[32 * changed + 31] ^= 0x01;
        // The verifier accepts one statement with one proof.
        bytes memory proof = hex"01";
        vm.mockCallRevert(address(landVerifier), bytes(""), bytes("proof"));
        vm.mockCall(
            address(landVerifier),
            abi.encodeCall(IProofVerifier.verifyProof, (0, keccak256(statement), proof)),
            bytes("")
        );
        if (_next(_r) == 0) {
            vm.mockCallRevert(
                address(signalService),
                abi.encodeWithSelector(ICheckpointStore.saveCheckpoint.selector),
                bytes("write")
            );
        }
        if (changed == 15) proof = hex"02";
        success_ = _callInbox(_caller, abi.encodeCall(IEtnaInbox.land, (input, leaves, proof)));
        vm.clearMockedCalls();
        if (success_) {
            _trackLanding(input.lastHeight);
            _trackSaved(input.lastHeight);
        }
    }

    /// @dev The leaves are fillers, but one may be the leaf of a record.
    function _nextLeaves(Reader memory _r) private returns (bytes32[] memory leaves_) {
        leaves_ = new bytes32[](_next(_r));
        for (uint256 i; i < leaves_.length; ++i) {
            leaves_[i] = bytes32(i);
        }
        uint256 index = _next(_r);
        bytes32 leaf = LibEtnaLandStatement.cutLeaf(_next(_r), _hash(_next(_r)), _hash(_next(_r)));
        if (index < leaves_.length) leaves_[index] = leaf;
    }

    /// @dev Serves the hash of a past block as L1 does: `blockhash` for 256 blocks, and the history
    /// contract for 8191.
    function _serveL1BlockHash(uint256 _blockNumber, bytes32 _blockHash) private {
        if (_blockNumber >= block.number || block.number - _blockNumber > 8191) return;
        if (block.number - _blockNumber <= 256) vm.setBlockhash(_blockNumber, _blockHash);
        vm.mockCall(_HISTORY, abi.encode(_blockNumber), abi.encode(_blockHash));
    }

    /// @dev With `_fallback`, the two calls of one DAO batch.
    function _recover(
        Reader memory _r,
        address _caller,
        bool _fallback
    )
        private
        returns (bool success_)
    {
        bytes memory data = _words(_r, IEtnaInbox.recover.selector, 4);
        uint256 entry = vm.snapshotState();
        success_ = !_fallback
            || _callInbox(_caller, abi.encodeCall(IEtnaInbox.setMinTotalStake, (type(uint256).max)));
        success_ = success_ && _callInbox(_caller, data);
        if (success_) _trackGeneration(uint256(_word(RECOVERY_GENERATION_SLOT)));
        else vm.revertToState(entry);
    }

    /// @dev The Unzen Inbox saves a checkpoint.
    function _forward(Reader memory _r) private returns (bool success_) {
        uint256 height = _next(_r);
        success_ = _callInbox(
            address(_unzen),
            abi.encodeWithSelector(
                EtnaInbox.saveCheckpoint.selector, height, bytes32("Unzen block"), _hash(_next(_r))
            )
        );
        if (success_) _trackSaved(height);
    }

    /// @dev Writes the counters by hand: no run reaches their limits by calls.
    function _plant(Reader memory _r) private returns (bool) {
        uint256 generation = _next(_r);
        _trackGeneration(generation);
        for (uint256 i; i < 5; ++i) {
            bytes32 word = vm.load(inboxProxy, _recordSlot(0, GENERATIONS_SLOT, i));
            vm.store(inboxProxy, _recordSlot(generation, GENERATIONS_SLOT, i), word);
        }
        vm.store(inboxProxy, bytes32(RECOVERY_GENERATION_SLOT), bytes32(generation));
        vm.store(inboxProxy, bytes32(RECOVERY_NONCE_SLOT), bytes32(_next(_r)));
        uint256 rules = _next(_r);
        uint256 times = uint256(_word(RULES_SCHEDULE_SLOT)) >> 96 << 96;
        vm.store(inboxProxy, bytes32(RULES_SCHEDULE_SLOT), bytes32(rules | rules << 48 | times));
        return true;
    }

    function _callInbox(address _caller, bytes memory _data) private returns (bool success_) {
        vm.prank(_caller);
        (success_,) = inboxProxy.call(_data);
    }

    /// @dev Full words, so that a value too wide for its type reaches the ABI decoder.
    function _words(
        Reader memory _r,
        bytes4 _selector,
        uint256 _count
    )
        private
        pure
        returns (bytes memory data_)
    {
        data_ = bytes.concat(_selector);
        for (uint256 i; i < _count; ++i) {
            data_ = bytes.concat(data_, bytes32(_next(_r)));
        }
    }

    /// @dev Returns the ABI encoding of the next key list, and names the list's hash. A valid key
    /// is `prefix ‖ X ‖ 7 zero bytes` with a 1-byte prefix, which keeps the order. An invalid key is
    /// the zero key.
    function _nextKeys(Reader memory _r) private returns (bytes memory) {
        uint256 count = _next(_r);
        uint256 digest = _add(0, count);
        bytes memory list = abi.encode(count);
        Reader memory keys = Reader(_keyList, 0);
        for (uint256 i; i < count; ++i) {
            uint256 index = _next(_r);
            keys.next = 34 * index;
            (uint256 prefix, uint256 x) = (_read(keys, 2), _read(keys, 32));
            digest = _add(_add(digest, prefix), x);
            bool valid = index < _VALID_KEYS || keys.next == keys.data.length;
            list = bytes.concat(
                list, valid ? abi.encode(prefix << 248 | x >> 8, x << 248) : new bytes(64)
            );
        }
        bytes32 hash = keccak256(bytes.concat(FALLBACK_KEYS_TAG, bytes32(uint256(64)), list));
        _numbers[hash] = digest + 2 ** 32;
        return bytes.concat(bytes32(uint256(32)), list);
    }

    // ---------------------------------------------------------------
    // The state of the contracts, in the order of the model's words
    // ---------------------------------------------------------------

    function _authorityDigest() private view returns (uint256 digest_) {
        assertEq(
            _word(CONFIG_HASH_SLOT),
            _switching || _landed.length != 0 ? _expectedConfigHash() : bytes32(0),
            "slot 252"
        );
        digest_ = _add(0, uint256(_word(RECOVERY_GENERATION_SLOT)));
        digest_ = _add(digest_, uint256(_word(LAST_CHECKPOINT_HEIGHT_SLOT)));
        digest_ = _add(digest_, _number(_word(LAST_CHECKPOINT_HASH_SLOT)));
        digest_ = _add(digest_, uint256(_word(RECOVERY_NONCE_SLOT)));
        digest_ = _add(digest_, uint256(_word(RULES_SCHEDULE_SLOT)));
    }

    function _settingsDigest() private view returns (uint256 digest_) {
        digest_ = _add(0, _number(_word(FALLBACK_KEYS_HASH_SLOT)));
        digest_ = _add(digest_, uint256(_word(MIN_TOTAL_STAKE_SLOT)));
        uint256 count = uint256(_word(FALLBACK_KEYS_SLOT));
        digest_ = _add(digest_, count);
        uint256 list = uint256(keccak256(abi.encode(FALLBACK_KEYS_SLOT)));
        for (uint256 i; i < count; ++i) {
            (uint256 head, uint256 tail) =
                (uint256(_word(list + 2 * i)), uint256(_word(list + 2 * i + 1)));
            assertEq(tail & type(uint56).max, 0, "the last 7 bytes of a key");
            digest_ = _add(_add(digest_, head >> 248), head << 8 | tail >> 56);
        }
        assertEq(_word(list + 2 * count), 0, "the word after the key list");
    }

    function _landingsDigest() private view returns (uint256 digest_) {
        for (uint256 i = _landed.length; i != 0; --i) {
            uint256 height = _landed[i - 1];
            digest_ = _add(digest_, uint256(_record(height, LANDINGS_SLOT, 0)));
            digest_ = _add(digest_, _number(_record(height, LANDINGS_SLOT, 1)));
            digest_ = _add(digest_, _number(_record(height, LANDINGS_SLOT, 2)));
        }
    }

    function _generationsDigest() private view returns (uint256 digest_) {
        for (uint256 i = _generations.length; i != 0; --i) {
            for (uint256 k; k < 5; ++k) {
                bytes32 word = _record(_generations[i - 1], GENERATIONS_SLOT, k);
                digest_ = _add(digest_, k == 3 ? _number(word) : uint256(word));
            }
        }
    }

    function _signalsDigest(uint256 _operation) private returns (uint256 digest_) {
        for (uint256 i = _saved.length; i != 0; --i) {
            bytes32 stateRoot = vm.load(address(signalService), _signalSlot(_saved[i - 1]));
            digest_ = _add(digest_, _number(stateRoot));
        }
        if (_operation == 1) {
            // The service stores no block hash, so the event shows the checkpoint of the landing.
            Vm.Log memory log = vm.getRecordedLogs()[0];
            assertEq(log.topics[0], ICheckpointStore.CheckpointSaved.selector, "saved checkpoint");
            (bytes32 blockHash, bytes32 stateRoot) = abi.decode(log.data, (bytes32, bytes32));
            digest_ = _add(digest_, uint256(log.topics[1]));
            digest_ = _add(_add(digest_, _number(blockHash)), _number(stateRoot));
        }
    }

    /// @dev Every slot that the call wrote is one that a digest covers. The start also writes slot 0,
    /// the initializer's version.
    function _checkWrites(uint256 _operation, string memory _at) private {
        uint256 list = uint256(keccak256(abi.encode(FALLBACK_KEYS_SLOT)));
        (, bytes32[] memory slots) = vm.accesses(inboxProxy);
        for (uint256 i; i < slots.length; ++i) {
            uint256 slot = uint256(slots[i]);
            bool single = slot == 0
                ? _operation == 0
                : slot >= RECOVERY_GENERATION_SLOT && slot < FIRST_GAP_SLOT;
            bool key = slot >= list && slot < list + 256;
            assertTrue(single || key || _covered[slots[i]], string.concat(_at, ": Inbox write"));
        }
        (, slots) = vm.accesses(address(signalService));
        for (uint256 i; i < slots.length; ++i) {
            assertTrue(_covered[slots[i]], string.concat(_at, ": SignalService write"));
        }
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Reads the next number: its length in one byte, then its bytes.
    function _next(Reader memory _r) private pure returns (uint256) {
        return _read(_r, _read(_r, 1));
    }

    function _trackLanding(uint256 _height) private {
        _landed.push(_height);
        for (uint256 i; i < 3; ++i) {
            _covered[_recordSlot(_height, LANDINGS_SLOT, i)] = true;
        }
    }

    function _trackGeneration(uint256 _generation) private {
        _generations.push(_generation);
        for (uint256 i; i < 5; ++i) {
            _covered[_recordSlot(_generation, GENERATIONS_SLOT, i)] = true;
        }
    }

    function _trackSaved(uint256 _height) private {
        _saved.push(_height);
        _covered[_signalSlot(_height)] = true;
    }

    /// @dev Returns the word for the hash that a run calls `_id`; 0 is the zero word.
    function _hash(uint256 _id) private returns (bytes32 word_) {
        if (_id == 0) return 0;
        word_ = keccak256(abi.encode("hash", _id));
        _numbers[word_] = _id;
    }

    function _number(bytes32 _value) private view returns (uint256 number_) {
        number_ = _numbers[_value];
        assertTrue(_value == 0 || number_ != 0, "a hash that the run does not name");
    }

    /// @dev Account 1 is the owner, this contract.
    function _account(uint256 _id) private view returns (address) {
        return _id == 1 ? address(this) : address(uint160(0x100000 + _id));
    }

    function _expectedConfigHash() private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                bytes32("ETNA_CONFIG_V1"),
                uint256(L2_CHAIN_ID),
                ETNA_STAKING,
                uint256(UNSETTLED_LIMIT)
            )
        );
    }

    function _word(uint256 _slot) private view returns (bytes32) {
        return vm.load(inboxProxy, bytes32(_slot));
    }

    function _record(uint256 _key, uint256 _slot, uint256 _i) private view returns (bytes32) {
        return vm.load(inboxProxy, _recordSlot(_key, _slot, _i));
    }

    /// @dev Returns the slot of word `_i` of the record at `_key` of the mapping at `_slot`.
    function _recordSlot(
        uint256 _key,
        uint256 _slot,
        uint256 _i
    )
        private
        pure
        returns (bytes32)
    {
        return bytes32(uint256(keccak256(abi.encode(_key, _slot))) + _i);
    }

    /// @dev Returns the slot of the state root that the SignalService stores for `_height`.
    function _signalSlot(uint256 _height) private pure returns (bytes32) {
        return _recordSlot(_height, uint256(_recordSlot(1, _SIGNAL_CHECKPOINTS_SLOT, 0)), 1);
    }
}
