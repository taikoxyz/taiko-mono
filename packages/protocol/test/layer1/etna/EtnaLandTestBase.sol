// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { LibEtnaLandStatement } from "./LibEtnaLandStatement.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";

/// @title EtnaLandTestBase
/// @notice Lands batches on an Inbox set up like the Lean example chain
/// (`Etna.Design.Examples`): genesis hash `bytes32(100)`, initialized at L1 block 1, three forced
/// inclusions saved, and L1 at block 11 with reference block 10 hashing to `bytes32(999)`.
/// @dev The committed chain extends the Lean `cutAt` table to every height. A suite that lands
/// beyond height 18 must save enough forced inclusions or lower the input's head.
abstract contract EtnaLandTestBase is EtnaInboxTestBase {
    /// @dev The committed chain consumes one forced inclusion every `K` blocks.
    uint256 internal constant K = 6;

    /// @dev The mock verifier ignores the proof bytes.
    bytes internal constant PROOF = "etna proof";

    uint256 internal constant LEAN_FORCED_INCLUSIONS = 3;

    uint256 internal constant LEAN_REFERENCE_BLOCK = 10;
    bytes32 internal constant LEAN_REFERENCE_HASH = bytes32(uint256(999));

    uint256 internal l1ReferenceBlockNumber;
    bytes32 internal l1ReferenceBlockHash;

    bytes32[] internal blobHashes;

    function setUp() public virtual override {
        super.setUp();
        _upgradeAndInit(inboxImpl, _leanInitParams());
        vm.deal(Alice, 1000 ether);
        _saveForcedInclusions(LEAN_FORCED_INCLUSIONS);
        vm.roll(LEAN_REFERENCE_BLOCK + 1);
        _setReference(LEAN_REFERENCE_BLOCK, LEAN_REFERENCE_HASH);
        _setBlobCount(2);
    }

    /// @dev `setUp` initializes the Inbox itself, with the Lean genesis hash.
    function _initializeOnSetUp() internal pure virtual override returns (bool) {
        return false;
    }

    // ---------------------------------------------------------------
    // The committed chain
    // ---------------------------------------------------------------

    /// @dev EL hash 100 + x, Comet hash 200 + x (0 at x = 0), forced inclusion cursor x / 6.
    function _cut(uint256 _x)
        internal
        pure
        virtual
        returns (bytes32 el_, bytes32 comet_, uint256 head_)
    {
        return (bytes32(100 + _x), _x == 0 ? bytes32(0) : bytes32(200 + _x), _x / K);
    }

    function _stateRoot(uint256 _x) internal pure virtual returns (bytes32) {
        return bytes32(300 + _x);
    }

    function _leafOf(
        uint256 _x,
        bytes32 _el,
        bytes32 _comet,
        uint256 _head
    )
        internal
        pure
        returns (bytes32)
    {
        return LibEtnaLandStatement.cutLeaf(_x, _el, _comet, _head);
    }

    function _leaf(uint256 _x) internal pure returns (bytes32) {
        (bytes32 el, bytes32 comet, uint256 head) = _cut(_x);
        return _leafOf(_x, el, comet, head);
    }

    /// @dev The leaves strictly between `_p` and `_h`.
    function _leaves(uint256 _p, uint256 _h) internal pure returns (bytes32[] memory leaves_) {
        leaves_ = new bytes32[](_h - _p - 1);
        for (uint256 i; i < leaves_.length; ++i) {
            leaves_[i] = _leaf(_p + i + 1);
        }
    }

    function _input(
        uint256 _p,
        uint256 _h
    )
        internal
        view
        returns (IEtnaInbox.LandInput memory)
    {
        (bytes32 el, bytes32 comet, uint256 head) = _cut(_h);
        return IEtnaInbox.LandInput({
            parentHeight: _p,
            lastHeight: _h,
            lastBlockHash: el,
            lastCometHash: comet,
            lastStateRoot: _stateRoot(_h),
            l1ReferenceBlockNumber: l1ReferenceBlockNumber,
            forcedInclusionHead: head
        });
    }

    /// @dev The record `(_parent, _generation, _head)` with the committed hashes at `_x`.
    function _record(
        uint256 _parent,
        uint256 _generation,
        uint256 _head,
        uint256 _x
    )
        internal
        pure
        returns (IEtnaInbox.Landing memory)
    {
        (bytes32 el, bytes32 comet,) = _cut(_x);
        return IEtnaInbox.Landing({
            parentHeight: uint48(_parent),
            generation: uint48(_generation),
            head: uint48(_head),
            elHash: el,
            cometHash: comet
        });
    }

    // ---------------------------------------------------------------
    // Appendix A, rebuilt
    // ---------------------------------------------------------------

    /// @dev Under the stored generation.
    function _cutHash(
        IEtnaInbox.LandInput memory _in,
        bytes32[] memory _leafList
    )
        internal
        view
        returns (bytes32)
    {
        return LibEtnaLandStatement.cutHash(
            _inbox().recoveryGeneration(), _in.parentHeight, _in.lastHeight, _leafList
        );
    }

    function _statement(
        IEtnaInbox.LandInput memory _in,
        IEtnaInbox.Landing memory _origin,
        bytes32 _cutHashValue
    )
        internal
        view
        returns (bytes32)
    {
        bytes memory preimage = _statementPreimage(_in, _origin, _cutHashValue);
        assertEq(preimage.length, 608, "19 statement words");
        return keccak256(preimage);
    }

    /// @dev Rebuilt independently of the contract; reads only the Inbox's generation, config hash
    /// and L2 chain id.
    function _statementPreimage(
        IEtnaInbox.LandInput memory _in,
        IEtnaInbox.Landing memory _origin,
        bytes32 _cutHashValue
    )
        internal
        view
        returns (bytes memory)
    {
        return LibEtnaLandStatement.statement(
            LibEtnaLandStatement.Context({
                l2ChainId: _inbox().l2ChainId(),
                inbox: inboxProxy,
                generation: _inbox().recoveryGeneration(),
                configHash: _inbox().configHash()
            }),
            _in,
            _origin,
            l1ReferenceBlockHash,
            blobHashes,
            _cutHashValue
        );
    }

    // ---------------------------------------------------------------
    // Landing
    // ---------------------------------------------------------------

    function _land(
        uint256 _p,
        uint256 _h
    )
        internal
        returns (IEtnaInbox.LandInput memory input_)
    {
        input_ = _input(_p, _h);
        _land(input_, _leaves(_p, _h));
    }

    /// @dev The call expectation is not counted, so a suite may land the same transaction again
    /// after `vm.revertToState`.
    function _land(
        IEtnaInbox.LandInput memory _in,
        bytes32[] memory _leafList
    )
        internal
        returns (bytes32 statement_)
    {
        bytes32 cutHash = _cutHash(_in, _leafList);
        statement_ = _statement(_in, _inbox().landings(_in.parentHeight), cutHash);
        uint256 c = _inbox().lastCheckpoint().height;

        vm.blobhashes(blobHashes);
        vm.expectCall(
            address(landVerifier),
            abi.encodeCall(IProofVerifier.verifyProof, (0, statement_, PROOF))
        );
        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.Landed(_in.parentHeight, c, _in.lastHeight, cutHash, 1);
        vm.prank(Bob);
        _inbox().land(_in, _leafList, PROOF);
    }

    function _expectLandRevert(
        IEtnaInbox.LandInput memory _in,
        bytes32[] memory _leafList,
        bytes4 _selector
    )
        internal
    {
        bytes32[8] memory before = _landingState(_in.lastHeight);
        vm.blobhashes(blobHashes);
        vm.expectRevert(_selector);
        vm.prank(Bob);
        _inbox().land(_in, _leafList, PROOF);
        bytes32[8] memory afterRevert = _landingState(_in.lastHeight);
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterRevert[i], before[i], "no state change");
        }
    }

    // ---------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------

    function _leanInitParams() internal pure returns (IEtnaInbox.InitParams memory params_) {
        params_ = _defaultInitParams();
        (params_.genesisBlockHash,,) = _cut(0);
    }

    function _setReference(uint256 _number, bytes32 _hash) internal {
        (l1ReferenceBlockNumber, l1ReferenceBlockHash) = (_number, _hash);
        if (_number < block.number) vm.setBlockhash(_number, _hash);
    }

    function _setBlobCount(uint256 _count) internal {
        delete blobHashes;
        for (uint256 i; i < _count; ++i) {
            blobHashes.push(_blobHash(i));
        }
    }

    function _blobHash(uint256 _i) internal pure returns (bytes32) {
        return bytes32((uint256(1) << 248) | (uint256(keccak256(abi.encode("etna blob", _i))) >> 8));
    }

    function _saveForcedInclusions(uint256 _count) internal returns (uint256 feesWei_) {
        for (uint256 i; i < _count; ++i) {
            uint256 fee = uint256(_inbox().getCurrentForcedInclusionFee()) * 1 gwei;
            (, uint48 tail) = _inbox().getForcedInclusionState();
            vm.prank(Alice);
            _inbox().saveForcedInclusion{ value: fee }(abi.encodePacked("forced", uint256(tail)));
            feesWei_ += fee;
        }
    }

    function _upgradeWithMaxBatchBlocks(uint64 _maxBatchBlocks) internal {
        IEtnaInbox.Config memory config = _defaultConfig();
        config.maxBatchBlocks = _maxBatchBlocks;
        _inbox().upgradeTo(address(_newInboxImpl(config)));
    }

    function _isCall(VmSafe.AccountAccessKind _kind) internal pure returns (bool) {
        return _kind == VmSafe.AccountAccessKind.Call
            || _kind == VmSafe.AccountAccessKind.DelegateCall
            || _kind == VmSafe.AccountAccessKind.CallCode
            || _kind == VmSafe.AccountAccessKind.StaticCall
            || _kind == VmSafe.AccountAccessKind.Create;
    }

    // ---------------------------------------------------------------
    // Storage helpers
    // ---------------------------------------------------------------

    function _inbox() internal view returns (EtnaInbox) {
        return EtnaInbox(inboxProxy);
    }

    function _inboxWord(uint256 _slot) internal view returns (bytes32) {
        return vm.load(inboxProxy, bytes32(_slot));
    }

    function _storeInboxWord(uint256 _slot, bytes32 _word) internal {
        vm.store(inboxProxy, bytes32(_slot), _word);
    }

    /// @dev The first of the three slot 285 words of `landings[_height]`.
    function _landingSlot(uint256 _height) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(_height, LANDINGS_SLOT)));
    }

    /// @dev The first of the five slot 290 words of `origins[_generation]`.
    function _originSlot(uint256 _generation) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(_generation, ORIGINS_SLOT)));
    }

    function _landingWord1(
        uint256 _parentHeight,
        uint256 _generation,
        uint256 _head
    )
        internal
        pure
        returns (bytes32)
    {
        return bytes32(_parentHeight | (_generation << 48) | (_head << 96));
    }

    function _plantLanding(uint256 _height, IEtnaInbox.Landing memory _landing) internal {
        uint256 slot = _landingSlot(_height);
        _storeInboxWord(
            slot, _landingWord1(_landing.parentHeight, _landing.generation, _landing.head)
        );
        _storeInboxWord(slot + 1, _landing.elHash);
        _storeInboxWord(slot + 2, _landing.cometHash);
    }

    /// @dev As a recovery at `_startHeight` would, except the fallback key hash no landing reads.
    function _plantGeneration(uint256 _generation, uint256 _startHeight) internal {
        _storeInboxWord(RECOVERY_GENERATION_SLOT, bytes32(_generation));
        uint256 slot = _originSlot(_generation);
        _storeInboxWord(slot, bytes32(_startHeight));
        _storeInboxWord(slot + 1, bytes32(block.number));
        _storeInboxWord(slot + 2, bytes32(block.timestamp));
        _storeInboxWord(slot + 4, _inboxWord(FORCED_INCLUSION_CONFIG_SLOT));
    }

    /// @dev As an Inbox upgrade would: no Inbox function writes the slot after `init`.
    function _rewriteSlot282(uint256 _delay, uint256 _maxAnchorAge) internal {
        _storeInboxWord(FORCED_INCLUSION_CONFIG_SLOT, bytes32(_delay | (_maxAnchorAge << 48)));
    }

    function _plantQueue(uint256 _head, uint256 _tail) internal {
        _storeInboxWord(FORCED_INCLUSION_HEAD_TAIL_SLOT, bytes32(_head | (_tail << 48)));
    }

    function _assertLanding(
        uint256 _height,
        IEtnaInbox.Landing memory _expected
    )
        internal
        view
    {
        IEtnaInbox.Landing memory landing = _inbox().landings(_height);
        assertEq(landing.parentHeight, _expected.parentHeight, "landing parentHeight");
        assertEq(landing.generation, _expected.generation, "landing generation");
        assertEq(landing.head, _expected.head, "landing head");
        assertEq(landing.elHash, _expected.elHash, "landing elHash");
        assertEq(landing.cometHash, _expected.cometHash, "landing cometHash");
        uint256 slot = _landingSlot(_height);
        assertEq(
            _inboxWord(slot),
            _landingWord1(_expected.parentHeight, _expected.generation, _expected.head),
            "slot 285 word 1"
        );
        assertEq(_inboxWord(slot + 1), _expected.elHash, "slot 285 word 2");
        assertEq(_inboxWord(slot + 2), _expected.cometHash, "slot 285 word 3");
        assertEq(_inboxWord(slot + 3), 0, "no slot 285 word 4");
    }

    function _assertCheckpoint(uint256 _height, bytes32 _blockHash) internal view {
        IEtnaInbox.LandedCheckpoint memory checkpoint = _inbox().lastCheckpoint();
        assertEq(checkpoint.height, _height, "checkpoint height");
        assertEq(checkpoint.blockHash, _blockHash, "checkpoint hash");
        assertEq(uint256(_inboxWord(LAST_CHECKPOINT_HEIGHT_SLOT)), _height, "slot 270");
        assertEq(_inboxWord(LAST_CHECKPOINT_HASH_SLOT), _blockHash, "slot 271");
    }

    function _assertQueue(uint256 _head, uint256 _tail) internal view {
        (uint48 head, uint48 tail) = _inbox().getForcedInclusionState();
        assertEq(head, _head, "queue head");
        assertEq(tail, _tail, "queue tail");
    }

    // ---------------------------------------------------------------
    // Private helpers
    // ---------------------------------------------------------------

    function _landingState(uint256 _height) private view returns (bytes32[8] memory words_) {
        words_[0] = _inboxWord(RECOVERY_GENERATION_SLOT);
        words_[1] = _inboxWord(CONFIG_HASH_SLOT);
        words_[2] = _inboxWord(LAST_CHECKPOINT_HEIGHT_SLOT);
        words_[3] = _inboxWord(LAST_CHECKPOINT_HASH_SLOT);
        words_[4] = _inboxWord(FORCED_INCLUSION_HEAD_TAIL_SLOT);
        uint256 slot = _landingSlot(_height);
        words_[5] = _inboxWord(slot);
        words_[6] = _inboxWord(slot + 1);
        words_[7] = _inboxWord(slot + 2);
    }
}
