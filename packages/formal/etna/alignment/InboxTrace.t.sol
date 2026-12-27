// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { VmSafe } from "forge-std/src/Vm.sol";
import { console2 } from "forge-std/src/console2.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import { MockLandProofVerifier } from "test/layer1/etna/EtnaInboxTestBase.sol";
import { EtnaLandTestBase } from "test/layer1/etna/EtnaLandTestBase.sol";
import { LibEtnaLandStatement } from "test/layer1/etna/LibEtnaLandStatement.sol";

contract InboxTraceTest is EtnaLandTestBase {
    // Model height 39 corresponds to the fixture's genesis.
    uint256 private constant OFFSET = 39;
    uint256 private validUntil;
    uint256 private authorizedHeight;
    bytes private savedRecovery;
    bytes private savedInvalidation;
    bytes32 private generationZero;
    bytes32[4] private savedStatements;

    enum Trial {
        Original,
        WriteFailure,
        Gap,
        Short,
        WrongEL,
        WrongComet,
        Suffix,
        ParentComet,
        Interior,
        Recover,
        Invalidate,
        Expire,
        Fresh
    }

    error SaveFailed();

    function _initializeTrace(uint256 expectedHeight) private {
        _land(0, 1);
        authorizedHeight = expectedHeight;
        validUntil = vm.getBlockTimestamp();
        // An earlier revert can mask a refreshed nonce or deadline. Pin the original calldata.
        savedRecovery = abi.encodeCall(IEtnaInbox.recover, (expectedHeight, 0, validUntil, 0));
        savedInvalidation = abi.encodeCall(IEtnaInbox.invalidateRecoveryNonce, (0));
        generationZero = keccak256(abi.encode(_generationRecord(0)));
    }

    function _freeze(uint256 p, uint256 h) private {
        assertEq(_inbox().recoveryGeneration(), 0);
        _setPayload(p, h, false);
        savedStatements[p] = _statement(_input(p, h), _inbox().landings(p), _cutHash(_leaves(p, h)));
    }

    function test_inboxTrace() external {
        _initializeTrace(2);
        // Call directly so the fixture's expectEmit template stays out of the recorded events.
        vm.blobhashes(blobHashes);
        vm.recordLogs();
        _inbox().land(_input(1, 2), _leaves(1, 2), PROOF);
        _checkEvents(_input(1, 2), 1);
        _freeze(1, 5);
        _freeze(2, 5);
        uint256 initial = vm.snapshotState();

        if (vm.envExists("ETNA_CALLS")) {
            _modelCases(initial, vm.envUint("ETNA_CALLS", ","));
        } else {
            _settlementCases(initial);
            _recoveryCases(initial);
        }
    }

    // Start at 40. Both orders use the same generation-zero statement from 42 to 45.
    function test_commitTrace() external {
        _initializeTrace(3);
        uint256 initial = vm.snapshotState();
        if (vm.envExists("ETNA_CALLS")) {
            _modelCases(initial, vm.envUint("ETNA_CALLS", ","));
        } else {
            _start(initial, 24);
            _submit(24, 40, 42, Trial.Original);
            _submit(24, 42, 0, Trial.Recover);
            _submit(24, 42, 45, Trial.Original);
            _start(initial, 25);
            _submit(25, 40, 42, Trial.Original);
            _submit(25, 42, 45, Trial.Original);
            _submit(25, 42, 0, Trial.Recover);
        }
    }

    function _modelCases(uint256 initial, uint256[] memory calls) private {
        uint256 active;
        for (uint256 i; i < calls.length; i += 4) {
            uint256 id = calls[i];
            if (calls[i + 1] == 0 && calls[i + 2] == 0 && calls[i + 3] == 0) {
                require(id >= 100, "invalid trace start");
                active = id;
                _start(initial, id);
            } else {
                require(active != 0 && id == active, "missing trace start");
                _submit(id, calls[i + 1], calls[i + 2], Trial(calls[i + 3]));
            }
        }
    }

    // These schedules originate here, independently of the model's exported calls.
    function _settlementCases(uint256 initial) private {
        _start(initial, 1);
        _submit(1, 41, 42, Trial.Original);
        _submit(1, 42, 43, Trial.Original);
        _submit(1, 41, 44, Trial.Original);
        _start(initial, 2);
        _submit(2, 41, 44, Trial.Original);
        _submit(2, 41, 43, Trial.Original);
        _start(initial, 3);
        _submit(3, 41, 43, Trial.Original);
        _submit(3, 41, 43, Trial.Original);
        _start(initial, 4);
        _submit(4, 41, 42, Trial.Original);
        _submit(4, 41, 44, Trial.WriteFailure);
        _start(initial, 5);
        _submit(5, 41, 43, Trial.Original);
        _submit(5, 42, 44, Trial.Gap);
        _start(initial, 6);
        _submit(6, 41, 42, Trial.Original);
        _submit(6, 41, 44, Trial.Short);
        _start(initial, 7);
        _submit(7, 41, 42, Trial.Original);
        _submit(7, 41, 44, Trial.WrongEL);
        _start(initial, 8);
        _submit(8, 41, 42, Trial.Original);
        _submit(8, 42, 43, Trial.Original);
        _submit(8, 41, 44, Trial.WrongComet);
        _start(initial, 9);
        _submit(9, 41, 43, Trial.Original);
        _submit(9, 41, 44, Trial.Suffix);
        _start(initial, 10);
        _submit(10, 41, 44, Trial.ParentComet);
        _start(initial, 11);
        _submit(11, 41, 43, Trial.Interior);
        _start(initial, 12);
        _submit(12, 41, 44, Trial.Original);
        _submit(12, 41, 43, Trial.WriteFailure);
    }

    function _recoveryCases(uint256 initial) private {
        _start(initial, 13);
        _submit(13, 41, 44, Trial.Original);
        _submit(13, 41, 0, Trial.Recover);
        _start(initial, 14);
        _submit(14, 41, 0, Trial.Recover);
        _submit(14, 41, 44, Trial.Original);
        _start(initial, 15);
        _submit(15, 41, 0, Trial.Recover);
        _submit(15, 40, 44, Trial.Original);
        _start(initial, 16);
        _submit(16, 0, 0, Trial.Invalidate);
        _submit(16, 41, 0, Trial.Recover);
        _submit(16, 41, 44, Trial.Original);
        _start(initial, 17);
        _submit(17, 0, 0, Trial.Expire);
        _submit(17, 41, 0, Trial.Recover);
        _submit(17, 41, 44, Trial.Original);
        _start(initial, 18);
        _submit(18, 41, 0, Trial.Recover);
        _submit(18, 41, 44, Trial.Original);
        _submit(18, 41, 42, Trial.Fresh);
        _start(initial, 19);
        _submit(19, 41, 0, Trial.Recover);
        _submit(19, 41, 42, Trial.Fresh);
        _submit(19, 41, 44, Trial.Original);
        _start(initial, 20);
        _submit(20, 41, 44, Trial.WriteFailure);
        _submit(20, 41, 0, Trial.Recover);
        _submit(20, 41, 42, Trial.Fresh);
        _start(initial, 21);
        _submit(21, 0, 0, Trial.Expire);
        _submit(21, 0, 0, Trial.Invalidate);
        _submit(21, 41, 44, Trial.Original);
        _submit(21, 41, 0, Trial.Recover);
        _start(initial, 22);
        _submit(22, 0, 0, Trial.Invalidate);
        _submit(22, 0, 0, Trial.Expire);
        _submit(22, 41, 0, Trial.Recover);
        _submit(22, 41, 44, Trial.Original);
        _start(initial, 23);
        _submit(23, 41, 0, Trial.Recover);
        _submit(23, 41, 42, Trial.Fresh);
        _submit(23, 40, 44, Trial.Original);
    }

    function _start(uint256 initial, uint256 id) private {
        assertTrue(vm.revertToState(initial));
        vm.warp(validUntil);
        assertEq(vm.getBlockTimestamp(), validUntil);
        _observe(id, 0, 0, Trial.Original, 0);
    }

    function _authorization(uint256 parent, Trial trial) private returns (uint256) {
        bool recover = trial == Trial.Recover;
        assertEq(parent, recover ? OFFSET + authorizedHeight : 0);
        if (trial == Trial.Expire) {
            assertEq(vm.getBlockTimestamp(), validUntil);
            vm.warp(validUntil + 1);
            assertEq(vm.getBlockTimestamp(), validUntil + 1);
            return 0;
        }
        bytes memory request = recover
            ? abi.encodeCall(IEtnaInbox.recover, (parent - OFFSET, 0, validUntil, 0))
            : abi.encodeCall(IEtnaInbox.invalidateRecoveryNonce, (0));
        assertEq(request, recover ? savedRecovery : savedInvalidation, "authorization changed");
        vm.recordLogs();
        (bool success, bytes memory result) = inboxProxy.call(request);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        if (!success) {
            assertEq(logs.length, 0);
            return _status(result);
        }
        assertEq(result.length, 0);
        assertEq(logs.length, recover ? 2 : 1);
        assertEq(logs[0].emitter, inboxProxy);
        if (recover) {
            assertEq(logs[0].topics.length, 2);
            assertEq(logs[0].topics[0], IEtnaInbox.Recovered.selector);
            assertEq(uint256(logs[0].topics[1]), 1);
            assertEq(logs[0].data, abi.encode(authorizedHeight));
            assertEq(logs[1].emitter, inboxProxy);
            assertEq(logs[1].topics.length, 1);
            assertEq(logs[1].topics[0], IEtnaInbox.RulesScheduleUpdated.selector);
            assertEq(logs[1].data, abi.encode(uint256(0)));
        } else {
            assertEq(logs[0].topics.length, 1);
            assertEq(logs[0].topics[0], IEtnaInbox.RecoveryNonceInvalidated.selector);
            assertEq(logs[0].data, abi.encode(uint256(0)));
        }
        return 0;
    }

    function _submit(uint256 id, uint256 parent, uint256 tip, Trial trial) private {
        if (trial >= Trial.Recover && trial <= Trial.Expire) {
            assertEq(tip, 0);
            uint256 result = _authorization(parent, trial);
            _observe(id, parent, tip, trial, result);
            return;
        }
        uint256 p = parent - OFFSET;
        uint256 h = tip - OFFSET;
        IEtnaInbox.LandInput memory input = _input(p, h);
        if (trial == Trial.Fresh) {
            assertTrue(p == 2 && h == 3 && _inbox().recoveryGeneration() == 1);
            // The replacement block has distinct EL, Comet, root and blob fixture identities.
            (input.lastBlockHash, input.lastCometHash) = _cut(h + 10);
            input.lastStateRoot = _stateRoot(h + 10);
        }
        assertEq(input.parentHeight + OFFSET, parent, "requested parent");
        assertEq(input.lastHeight + OFFSET, tip, "requested tip");
        uint256 frontier = _inbox().lastCheckpoint().height;
        bytes32[] memory leaves = _prepare(input, frontier, trial);
        _checkDelivery(input, leaves, frontier, trial);
        if (trial == Trial.WriteFailure) {
            ICheckpointStore.Checkpoint memory saved =
                ICheckpointStore.Checkpoint(uint48(h), input.lastBlockHash, input.lastStateRoot);
            vm.mockCallRevert(
                address(signalService),
                abi.encodeCall(ICheckpointStore.saveCheckpoint, (saved)),
                abi.encodeWithSelector(SaveFailed.selector)
            );
        }
        uint256 status;
        vm.recordLogs();
        vm.prank(address(0x1234));
        try _inbox().land(input, leaves, PROOF) {
            _checkEvents(input, frontier);
        } catch (bytes memory reason) {
            assertEq(vm.getRecordedLogs().length, 0);
            status = _status(reason);
        }
        if (trial == Trial.WriteFailure) vm.clearMockedCalls();
        _observe(id, input.parentHeight + OFFSET, input.lastHeight + OFFSET, trial, status);
        if (p == 1 && h == 3) {
            assertEq(status, 0);
            _freeze(3, 6);
        }
    }

    function _status(bytes memory reason) private pure returns (uint256) {
        require(reason.length == 4, "unexpected revert data");
        bytes4 code = bytes4(reason);
        if (code == EtnaInbox.AlreadySettled.selector) return 1;
        if (code == EtnaInbox.MissingParentLanding.selector) return 2;
        if (code == EtnaInbox.LeafCountMismatch.selector) return 3;
        if (code == EtnaInbox.FrontierLeafMismatch.selector) return 4;
        if (code == MockLandProofVerifier.ProofRejected.selector) return 5;
        if (code == SaveFailed.selector) return 6;
        if (code == EtnaInbox.InvalidRange.selector) return 7;
        if (code == EtnaInbox.CheckpointMismatch.selector) return 8;
        if (code == EtnaInbox.RecoveryNonceMismatch.selector) return 9;
        if (code == EtnaInbox.AuthorizationExpired.selector) return 10;
        revert("unknown inbox error");
    }

    function _setPayload(uint256 p, uint256 h, bool fresh) private {
        delete blobHashes;
        for (uint256 i = p + 1; i <= h; ++i) {
            blobHashes.push(_blobHash(fresh ? i + 10 : i));
        }
    }

    // One fixture blob per height. The certificate always covers the full interval.
    function _prepare(
        IEtnaInbox.LandInput memory input,
        uint256 c,
        Trial trial
    )
        private
        returns (bytes32[] memory leaves)
    {
        uint256 p = input.parentHeight;
        uint256 h = input.lastHeight;
        leaves = _leaves(p, h);
        _setPayload(p, h, trial == Trial.Fresh);
        if (p == 3 && h == 6) {
            // Observe the actual verifier input, including after recovery changes its domain.
            bytes32 current = _statement(input, _inbox().landings(p), _cutHash(leaves));
            vm.expectCall(
                address(landVerifier),
                abi.encodeCall(IProofVerifier.verifyProof, (0, current, PROOF))
            );
            landVerifier.setExpectedStatementHash(savedStatements[p]);
        } else if ((p == 1 || p == 2) && h == 5 && trial <= Trial.WriteFailure) {
            landVerifier.setExpectedStatementHash(savedStatements[p]);
        } else {
            IEtnaInbox.Landing memory parent =
                trial == Trial.Gap ? _record(0, 0, p) : _inbox().landings(p);
            if (trial == Trial.ParentComet) (, parent.cometHash) = _cut(7);
            landVerifier.setExpectedStatementHash(_statement(input, parent, _cutHash(leaves)));
        }

        uint256 start = trial == Trial.Suffix ? c : p;
        bytes32[] memory delivered = new bytes32[](h - start);
        for (uint256 i; i < delivered.length; ++i) {
            delivered[i] = blobHashes[start - p + i];
        }
        vm.blobhashes(delivered);
        if (trial == Trial.Short) return _leaves(p + 1, h);
        if (trial == Trial.WrongEL || trial == Trial.WrongComet || trial == Trial.Interior) {
            uint256 k = trial == Trial.Interior ? p + 1 : c;
            (bytes32 el, bytes32 comet) = _cut(k);
            (bytes32 otherEL, bytes32 otherComet) = _cut(c == 4 ? 6 : 7);
            if (trial == Trial.WrongComet) comet = otherComet;
            else el = otherEL;
            leaves[k - p - 1] = _leafOf(k, el, comet);
        }
    }

    // Distinguish inputs with identical reverts using the fixture's EL=100+h, Comet=200+h.
    function _checkDelivery(
        IEtnaInbox.LandInput memory input,
        bytes32[] memory leaves,
        uint256 c,
        Trial trial
    )
        private
        view
    {
        uint256 p = input.parentHeight;
        uint256 h = input.lastHeight;
        uint256 identity = trial == Trial.Fresh ? 13 : h;
        assertEq(input.lastBlockHash, bytes32(100 + identity));
        assertEq(input.lastCometHash, bytes32(200 + identity));
        assertEq(input.lastStateRoot, bytes32(300 + identity));
        assertEq(input.l1ReferenceBlockNumber, l1ReferenceBlockNumber);
        if (trial == Trial.Gap) {
            assertTrue(p == 3 && h == 5 && c == 4);
            assertEq(_inbox().landings(p).elHash, bytes32(0));
        }
        IEtnaInbox.Landing memory parent = _record(0, 0, p);
        if (trial == Trial.ParentComet) parent.cometHash = bytes32(uint256(207));
        // Derive the certificate domain from its origin, never from the execution generation.
        bytes memory preimage = LibEtnaLandStatement.statement(
            LibEtnaLandStatement.Context(
                inboxProxy, trial == Trial.Fresh ? 1 : 0, _inbox().configHash()
            ),
            input,
            parent,
            l1ReferenceBlockHash,
            blobHashes,
            _cutHash(_leaves(p, h))
        );
        assertEq(landVerifier.expectedStatementHash(), keccak256(preimage));
        assertEq(blobHashes.length, h - p);
        uint256 start = trial == Trial.Suffix ? c : p;
        for (uint256 i = p + 1; i <= h; ++i) {
            bytes32 expected = _blobHash(trial == Trial.Fresh ? 13 : i);
            assertEq(blobHashes[i - p - 1], expected);
            if (i > start) assertEq(blobhash(i - start - 1), expected);
        }
        assertEq(blobhash(h - start), bytes32(0));
        uint256 first = p + (trial == Trial.Short ? 2 : 1);
        assertEq(leaves.length, h - first);
        for (uint256 k = first; k < h; ++k) {
            uint256 other = c == 4 ? 6 : 7;
            bool alterEL =
                (trial == Trial.WrongEL && k == c) || (trial == Trial.Interior && k == p + 1);
            bytes32 el = bytes32(100 + (alterEL ? other : k));
            bytes32 comet = bytes32(200 + (trial == Trial.WrongComet && k == c ? other : k));
            assertEq(leaves[k - first], _leafOf(k, el, comet));
        }
    }

    // EtnaSignalService only retains the root. Read the EL hash from its event.
    function _checkEvents(IEtnaInbox.LandInput memory input, uint256 frontier) private {
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        uint256 signals;
        uint256 landings;
        for (uint256 i; i < logs.length; ++i) {
            VmSafe.Log memory entry = logs[i];
            if (entry.topics.length == 0) continue;
            if (entry.topics[0] == ICheckpointStore.CheckpointSaved.selector) {
                assertEq(entry.emitter, address(signalService));
                assertEq(entry.topics.length, 2);
                assertEq(uint256(entry.topics[1]), input.lastHeight);
                assertEq(entry.data, abi.encode(input.lastBlockHash, input.lastStateRoot));
                ++signals;
            } else if (entry.topics[0] == IEtnaInbox.Landed.selector) {
                assertEq(entry.emitter, inboxProxy);
                assertEq(entry.topics.length, 4);
                assertEq(uint256(entry.topics[1]), input.parentHeight);
                assertEq(uint256(entry.topics[2]), frontier);
                assertEq(uint256(entry.topics[3]), input.lastHeight);
                ++landings;
            }
        }
        assertEq(signals, 1, "signal checkpoint count");
        assertEq(landings, 1, "landing count");
    }

    function _checkGenerations() private view {
        assertEq(keccak256(abi.encode(_generationRecord(0))), generationZero);
        IEtnaInbox.Generation memory expected;
        if (_inbox().recoveryGeneration() == 1) {
            expected = IEtnaInbox.Generation(
                authorizedHeight,
                block.number,
                validUntil,
                DEFAULT_FALLBACK_KEYS_HASH,
                uint48(MAX_ANCHOR_AGE)
            );
        }
        assertEq(abi.encode(_generationRecord(1)), abi.encode(expected));
    }

    function _observe(
        uint256 id,
        uint256 parent,
        uint256 tip,
        Trial trial,
        uint256 status
    )
        private
        view
    {
        IEtnaInbox.LandedCheckpoint memory checkpoint = _inbox().lastCheckpoint();
        _checkGenerations();
        assertEq(checkpoint.blockHash, _inbox().landings(checkpoint.height).elHash);
        uint256[16] memory row;
        row[0] = id;
        row[1] = parent;
        row[2] = tip;
        row[3] = uint256(trial);
        row[4] = status;
        row[5] = OFFSET + checkpoint.height;
        row[6] = _inbox().recoveryGeneration();
        row[7] = _inbox().recoveryNonce();
        row[13] = OFFSET + _currentStartHeight();
        row[14] = _inbox().landings(3).generation;
        for (uint48 h = 1; h <= 6; ++h) {
            IEtnaInbox.Landing memory record = _inbox().landings(h);
            bool fresh =
                authorizedHeight == 2 && h == 3 && row[6] == 1 && record.elHash != bytes32(0);
            assertEq(record.generation, fresh ? 1 : 0);
            uint256 identity = fresh ? 13 : h;
            try signalService.getCheckpoint(h) returns (ICheckpointStore.Checkpoint memory saved) {
                assertTrue(record.elHash != bytes32(0));
                assertEq(saved.blockNumber, h);
                assertEq(saved.blockHash, bytes32(0));
                assertEq(saved.stateRoot, _stateRoot(identity));
            } catch (bytes memory reason) {
                assertEq(record.elHash, bytes32(0));
                assertEq(
                    reason, abi.encodeWithSelector(SignalService.SS_CHECKPOINT_NOT_FOUND.selector)
                );
            }
            if (record.elHash == bytes32(0)) {
                assertEq(record.cometHash, bytes32(0));
                assertEq(record.parentHeight, 0);
            } else {
                (bytes32 blockHash, bytes32 cometHash) = _cut(identity);
                assertEq(record.elHash, blockHash);
                assertEq(record.cometHash, cometHash);
                row[h == 6 ? 15 : 7 + h] = OFFSET + record.parentHeight;
            }
        }
        string memory line = "ETNA";
        for (uint256 i; i < row.length; ++i) {
            line = string.concat(line, "|", vm.toString(row[i]));
        }
        console2.log(line);
    }
}
