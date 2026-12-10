// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IEtnaInbox} from "src/layer1/etna/iface/IEtnaInbox.sol";
import {EtnaInbox} from "src/layer1/etna/impl/EtnaInbox.sol";
import {EtnaInboxBootstrap} from "src/layer1/etna/impl/EtnaInboxBootstrap.sol";
import {IProofVerifier} from "src/layer1/verifiers/IProofVerifier.sol";
import {EtnaSignalService} from "src/shared/signal/EtnaSignalService.sol";
import {ICheckpointStore} from "src/shared/signal/ICheckpointStore.sol";
import {SignalService} from "src/shared/signal/SignalService.sol";

/// Only synthetic proofs for explicitly registered statements can pass.
contract StatementVerifier is IProofVerifier {
    mapping(bytes32 => bytes32) private proofs;
    error UnexpectedStatement();

    function register(bytes32 statement, bytes calldata proof) external {
        proofs[statement] = keccak256(proof);
    }

    function verifyProof(uint256 age, bytes32 statement, bytes calldata proof) external view {
        if (age != 0 || proofs[statement] != keccak256(proof)) revert UnexpectedStatement();
    }
}

contract InboxConformance is Test {
    EtnaInbox private inbox;
    EtnaSignalService private service;
    StatementVerifier private verifier;
    address private constant STAKING = address(0x1003);
    bytes32 private constant REFERENCE = bytes32(uint256(901));
    bytes32 private constant GENESIS = bytes32(uint256(100));
    bytes32 private constant GENESIS_ROOT = bytes32(uint256(300));

    struct Sample {
        IEtnaInbox.LandInput input;
        bytes32[] leaves;
        bytes32[] blobs;
        bytes proof;
        bytes32 statement;
        bytes callData;
    }

    function setUp() public {
        vm.chainId(31337);
        vm.roll(8);
        vm.warp(1000);
        verifier = new StatementVerifier();
        EtnaInboxBootstrap bootstrap = EtnaInboxBootstrap(
            address(
                new ERC1967Proxy(
                    address(new EtnaInboxBootstrap()), abi.encodeCall(EtnaInboxBootstrap.init, (address(this)))
                )
            )
        );
        service = EtnaSignalService(
            address(
                new ERC1967Proxy(
                    address(new EtnaSignalService(address(bootstrap), address(0x1004), address(0), false)),
                    abi.encodeCall(SignalService.init, (address(this)))
                )
            )
        );
        IEtnaInbox.Config memory config;
        config.proofVerifier = address(verifier);
        config.signalService = address(service);
        config.etnaStaking = STAKING;
        config.l2ChainId = 167001;
        config.maxBatchBlocks = 8;
        config.unsettledLimit = 16;
        config.forcedInclusionFeeInGwei = 1;
        config.forcedInclusionFeeDoubleThreshold = 10;
        config.protocolFeeRecipient = address(0x1005);
        IEtnaInbox.FallbackKey[] memory keys = new IEtnaInbox.FallbackKey[](1);
        // SEC2's public secp256k1 generator in compressed form.
        keys[0] = IEtnaInbox.FallbackKey(2, 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798);
        IEtnaInbox.InitParams memory init = IEtnaInbox.InitParams(GENESIS, GENESIS_ROOT, keys, 1, 120, 1200);
        bootstrap.upgradeToAndCall(address(new EtnaInbox(config)), abi.encodeCall(EtnaInbox.init, (init)));
        inbox = EtnaInbox(address(bootstrap));
        for (uint256 i; i < 3; ++i) {
            inbox.saveForcedInclusion{value: 1 gwei}(abi.encode("fixture FI", i));
        }
        vm.roll(11);
        vm.setBlockhash(10, REFERENCE);
        assertEq(service.getStateRoot(0), GENESIS_ROOT);
    }

    function _leaf(uint256 x, bytes32 el, bytes32 comet, uint256 head) private pure returns (bytes32) {
        return keccak256(abi.encode(x, el, comet, head));
    }

    function _sample(uint256 h, bytes32 stateRoot) private view returns (Sample memory s) {
        // Every vector begins at generation zero's genesis. Height x consumes x queue entries.
        s.input = IEtnaInbox.LandInput(0, h, bytes32(100 + h), bytes32(200 + h), stateRoot, 10, h);
        s.leaves = new bytes32[](h - 1);
        for (uint256 x = 1; x < h; ++x) {
            s.leaves[x - 1] = _leaf(x, bytes32(100 + x), bytes32(200 + x), x);
        }
        s.blobs = new bytes32[](2);
        s.blobs[0] = bytes32((uint256(1) << 248) | 17);
        s.blobs[1] = bytes32((uint256(1) << 248) | 33);
        s.proof = abi.encode("fixture verifier input", h);
        // Appendix A, ENC-A-29 through ENC-A-36. Four contiguous groups of static ABI words.
        bytes32 config = keccak256(abi.encode(bytes32("ETNA_CONFIG_V1"), uint256(167001), STAKING, uint256(16)));
        bytes32 cuts = keccak256(
            abi.encode(bytes32("ETNA_LAND_CUTS_V1"), uint256(0), uint256(0), h, keccak256(abi.encodePacked(s.leaves)))
        );
        bytes memory preimage = bytes.concat(
            abi.encode(bytes32("TAIKO_ETNA_LAND_V1"), uint256(31337), uint256(167001), address(inbox)),
            abi.encode(uint256(0), uint256(0), GENESIS, bytes32(0), config),
            abi.encode(h, bytes32(100 + h), bytes32(200 + h), stateRoot),
            abi.encode(uint256(10), REFERENCE, keccak256(abi.encodePacked(s.blobs)), uint256(0), h, cuts)
        );
        assertEq(preimage.length, 608);
        s.statement = keccak256(preimage);
        s.callData = abi.encodeCall(IEtnaInbox.land, (s.input, s.leaves, s.proof));
    }

    function _send(Sample memory s) private {
        vm.blobhashes(s.blobs);
        vm.expectCall(address(verifier), abi.encodeCall(IProofVerifier.verifyProof, (0, s.statement, s.proof)));
        (bool ok, bytes memory reason) = address(inbox).call(s.callData);
        assertTrue(ok, vm.toString(reason));
    }

    function _advance() private {
        Sample memory one = _sample(1, bytes32(uint256(301)));
        verifier.register(one.statement, one.proof);
        _send(one);
    }

    function _assertCheckpoint(uint48 h, uint48 parent) private view {
        IEtnaInbox.Landing memory record = inbox.landings(h);
        assertEq(inbox.lastCheckpoint().height, h);
        assertEq(inbox.lastCheckpoint().blockHash, bytes32(uint256(100) + h));
        assertEq(record.parentHeight, parent);
        assertEq(record.generation, 0);
        assertEq(record.elHash, bytes32(uint256(100) + h));
        assertEq(record.cometHash, bytes32(uint256(200) + h));
        assertEq(record.head, h);
        (uint48 head, uint48 tail) = inbox.getForcedInclusionState();
        assertEq(head, h);
        assertEq(tail, 3);
        assertEq(service.getStateRoot(h), bytes32(uint256(300) + h));
    }

    function testOverlapPreservesStatement() public {
        Sample memory original = _sample(3, bytes32(uint256(303)));
        verifier.register(original.statement, original.proof);
        _advance();
        _assertCheckpoint(1, 0);
        bytes32[] memory short = new bytes32[](1);
        short[0] = original.blobs[0];
        _assertBlobListRejected(original, short);
        bytes32[] memory reversed = new bytes32[](2);
        reversed[0] = original.blobs[1];
        reversed[1] = original.blobs[0];
        _assertBlobListRejected(original, reversed);
        _send(original);
        _assertCheckpoint(3, 1);
        assertEq(service.getStateRoot(1), bytes32(uint256(301)));
    }

    function _assertBlobListRejected(Sample memory original, bytes32[] memory other) private {
        vm.blobhashes(other);
        (bool ok, bytes memory reason) = address(inbox).call(original.callData);
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(StatementVerifier.UnexpectedStatement.selector));
    }

    function testFrontierIdentity() public {
        _advance();
        Sample memory original = _sample(3, bytes32(uint256(303)));
        vm.blobhashes(original.blobs);
        vm.expectCall(address(verifier), abi.encodePacked(IProofVerifier.verifyProof.selector), uint64(0));
        for (uint256 field; field < 3; ++field) {
            original.leaves[0] = _leaf(
                1,
                bytes32(uint256(field == 0 ? 102 : 101)),
                bytes32(uint256(field == 1 ? 202 : 201)),
                field == 2 ? 0 : 1
            );
            vm.expectRevert(IEtnaInbox.FrontierLeafMismatch.selector);
            inbox.land(original.input, original.leaves, original.proof);
        }
        _assertCheckpoint(1, 0);
    }

    function testRecoveryCoordinatesAndOrigin() public {
        uint256[] memory clear = new uint256[](0);
        bytes memory origin0 = abi.encode(inbox.origins(0));
        uint256 deadline = 1010;
        bytes memory approved = abi.encodeCall(IEtnaInbox.recover, (0, 0, 0, deadline, clear, 0));
        _advance();
        (bool ok, bytes memory reason) = address(inbox).call(approved);
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(IEtnaInbox.CheckpointMismatch.selector));
        vm.expectRevert(IEtnaInbox.GenerationMismatch.selector);
        inbox.recover(1, 1, 0, deadline, clear, 0);
        inbox.invalidateRecoveryNonce(0);
        vm.expectRevert(IEtnaInbox.RecoveryNonceMismatch.selector);
        inbox.recover(0, 1, 0, deadline, clear, 0);
        vm.warp(deadline);
        vm.expectRevert(IEtnaInbox.AuthorizationExpired.selector);
        inbox.recover(0, 1, 1, deadline - 1, clear, 0);
        inbox.recover(0, 1, 1, deadline, clear, 0);
        assertEq(inbox.recoveryGeneration(), 1);
        assertEq(inbox.recoveryNonce(), 2);
        IEtnaInbox.Origin memory origin = inbox.origins(1);
        assertEq(origin.startHeight, 1);
        assertEq(origin.l1BlockNumber, 11);
        assertEq(origin.l1Timestamp, deadline);
        assertEq(origin.fallbackKeysHash, inbox.fallbackKeysHash());
        assertEq(origin.forcedInclusionConfig.forcedInclusionDelay, 120);
        assertEq(origin.forcedInclusionConfig.maxAnchorAge, 1200);
        assertEq(abi.encode(inbox.origins(0)), origin0);
        _assertCheckpoint(1, 0);
        assertEq(service.getStateRoot(0), GENESIS_ROOT);
        _refusal(
            abi.encodeCall(IEtnaInbox.recover, (0, 1, 2, deadline, clear, 0)), IEtnaInbox.GenerationMismatch.selector, false
        );
    }

    // Fingerprint all declared fixed slots of both proxies, both implementation pointers
    // and the actual key, FI, landing, origin and checkpoint cells in this fixture.
    function _span(bytes32 state, address account, uint256 first, uint256 count) private view returns (bytes32) {
        for (uint256 i; i < count; ++i) {
            state = keccak256(abi.encode(state, vm.load(account, bytes32(first + i))));
        }
        return state;
    }

    function _fixtureStorage() private view returns (bytes32 state) {
        uint256 impl = uint256(keccak256("eip1967.proxy.implementation")) - 1;
        state = _span(state, address(inbox), impl, 1);
        state = _span(state, address(service), impl, 1);
        state = _span(state, address(inbox), 0, 301);
        state = _span(state, address(service), 0, 301);
        state = _span(state, address(inbox), uint256(keccak256(abi.encode(uint256(275)))), 2);
        for (uint256 i; i < 4; ++i) {
            if (i < 3) state = _span(state, address(inbox), uint256(keccak256(abi.encode(i, uint256(280)))), 2);
            state = _span(state, address(inbox), uint256(keccak256(abi.encode(i, uint256(285)))), 3);
            state = _span(
                state,
                address(service),
                uint256(keccak256(abi.encode(i, keccak256(abi.encode(uint256(1), uint256(254)))))),
                2
            );
        }
        for (uint256 g; g < 2; ++g) {
            state = _span(state, address(inbox), uint256(keccak256(abi.encode(g, uint256(290)))), 5);
        }
    }

    // Record attempted writes even when the EVM restores the entire call frame.
    event RefusalObserved(bytes4 selector, uint256 accesses, uint256 inboxWrites, bool checkpointWrite);

    function _refusal(bytes memory data, bytes4 expected, bool downstream) private {
        bytes32 before = _fixtureStorage();
        vm.startStateDiffRecording();
        (bool ok, bytes memory reason) = address(inbox).call(data);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSelector(expected));
        assertEq(_fixtureStorage(), before);
        uint256 writes;
        bool checkpointWrite;
        bool calledService;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory a = accesses[i];
            if (
                a.account == address(service) && a.accessor == address(inbox) && a.kind == VmSafe.AccountAccessKind.Call
            ) {
                calledService = true;
            }
            for (uint256 j; j < a.storageAccesses.length; ++j) {
                VmSafe.StorageAccess memory entry = a.storageAccesses[j];
                if (!entry.isWrite || entry.account != address(inbox)) continue;
                assertTrue(entry.reverted);
                ++writes;
                if (entry.slot == bytes32(uint256(270)) && entry.previousValue != entry.newValue) {
                    checkpointWrite = true;
                }
            }
        }
        assertGt(accesses.length, 0);
        if (!downstream) assertEq(writes, 0, "recovery input checks precede persistent writes");
        assertEq(checkpointWrite, downstream);
        assertEq(calledService, downstream);
        emit RefusalObserved(expected, accesses.length, writes, checkpointWrite);
    }

    function testRecoveryListAndRulesAtomicity() public {
        _advance();
        uint256[] memory list = new uint256[](2);
        list[0] = 2;
        list[1] = 1;
        _refusal(
            abi.encodeCall(IEtnaInbox.recover, (0, 1, 0, 1000, list, 0)), IEtnaInbox.FiToClearNotSorted.selector, false
        );
        list[0] = 1;
        list[1] = 3;
        _refusal(
            abi.encodeCall(IEtnaInbox.recover, (0, 1, 0, 1000, list, 0)), IEtnaInbox.FiIndexOutOfRange.selector, false
        );
        list[1] = 2;
        _refusal(abi.encodeCall(IEtnaInbox.recover, (0, 1, 0, 1000, list, 2)), IEtnaInbox.InvalidRules.selector, false);
    }

    function testCheckpointFailureRollsBackLanding() public {
        Sample memory s = _sample(1, bytes32(0));
        verifier.register(s.statement, s.proof);
        vm.blobhashes(s.blobs);
        bytes memory save = abi.encodeCall(
            ICheckpointStore.saveCheckpoint,
            (ICheckpointStore.Checkpoint(1, s.input.lastBlockHash, s.input.lastStateRoot))
        );
        // The verifier double admits this synthetic statement so the real service rejects its zero root.
        vm.expectCall(address(service), save);
        _refusal(s.callData, SignalService.SS_INVALID_CHECKPOINT.selector, true);
    }
}
