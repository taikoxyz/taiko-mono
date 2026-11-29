// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2Base } from "./TestBridge2Base.sol";
import { RLPWriter } from "@optimism/packages/contracts-bedrock/src/libraries/rlp/RLPWriter.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @dev A recipient that rejects every Ether transfer, so a delivery to it fails.
contract EtherRejectingRecipient {
    /// @notice Rejects every Ether transfer.
    receive() external payable {
        revert("rejected");
    }
}

/// @dev The end-to-end counterpart of `Bridge2_signalCache.t.sol`: the same read-only signal check,
/// driven through two real bridges and two UNMODIFIED `SignalService` contracts with real merkle
/// proofs, checkpoints saved through `saveCheckpoint`, and the production received-signal cache.
/// @dev The proofs are built here rather than captured from a chain. Each one is taken against
/// the state root of a minimal world state: the remote signal service is its only account, and
/// the proven signal slot is that account's only storage slot. A trie with a single entry is one
/// leaf node, so both the account proof and the storage proof are one node long. The slot's value,
/// and the account's nonce, balance and code hash, are read from the remote signal service as it
/// really is in the test EVM. `SignalService.t.sol` covers a multi-node proof captured on a chain.
contract TestBridge2_signalCacheMerkleProof is TestBridge2Base {
    uint256 private constant VALUE = 1 ether;

    /// @dev No proof at all, which a signal service accepts only for a cached signal.
    bytes private constant EMPTY_PROOF = "";

    /// @dev The slot of `Bridge.messageStatus`, see `Bridge_Layout.sol`.
    uint256 private constant MESSAGE_STATUS_SLOT = 252;

    /// @dev The slot of `Bridge._processedIds`, see `Bridge_Layout.sol`.
    uint256 private constant _PROCESSED_IDS_SLOT = 257;

    SignalService private tSignalService;
    Bridge private taikoBridge;
    EtherRejectingRecipient private rejectingRecipient;

    /// @dev The remote block the next checkpoint is saved for.
    uint48 private nextCheckpointBlock = 100;

    /// @dev Deploys the Taiko bridge and points two unmodified signal services at each other.
    function setUpOnTaiko() internal override {
        // Both signal services are the unmodified contract. Each attests to the storage of the
        // other, and takes its checkpoints from this test in place of the inbox or the anchor.
        tSignalService = deploySignalService(address(this), address(eSignalService), deployer);
        eSignalService.upgradeTo(
            address(new SignalService(address(this), address(tSignalService), address(0)))
        );

        taikoBridge = deployBridge(
            address(
                new Bridge(address(resolver), address(tSignalService), address(0), address(0), true)
            )
        );
        vm.deal(address(taikoBridge), 10_000 ether);

        rejectingRecipient = new EtherRejectingRecipient();
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    /// @notice A claim with a merkle proof leaves the signal service untouched and writes a single
    /// slot of the bridge: the word of its processed-ID bitmap that holds the message ID. The
    /// message gets no status entry.
    function test_processMessage_MerkleProofLeavesSignalServiceUnwritten() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        bytes32 statusSlot = keccak256(abi.encode(hash, MESSAGE_STATUS_SLOT));
        bytes32 wordSlot = keccak256(
            abi.encode(
                uint256(sent.id) >> 8,
                keccak256(abi.encode(uint256(sent.srcChainId), _PROCESSED_IDS_SLOT))
            )
        );
        // The message carries no fee, so no gas is measured, and nothing is ever cached.
        Bridge.ProcessingStats memory stats;
        stats.proofSize = uint32(proof.length);
        stats.processedByRelayer = true;
        vm.chainId(taikoChainId);

        vm.expectCall(
            address(tSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (ethereumChainId, address(eBridge), hash, proof)
            ),
            1
        );
        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.MessageProcessed(hash, sent, stats);

        vm.record();
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            taikoBridge.processMessage(sent, proof);
        (, bytes32[] memory bridgeWrites) = vm.accesses(address(taikoBridge));
        _assertReadButNotWritten(tSignalService);

        assertEq(bridgeWrites.length, 1, "bridge storage writes");
        assertEq(bridgeWrites[0], wordSlot, "bridge wrote a slot other than the bitmap word");
        assertEq(vm.load(address(taikoBridge), statusSlot), bytes32(0), "status entry");
        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        _assertMessageDelivered(taikoBridge, sent);
        assertEq(Zachary.balance, VALUE);

        // Nothing was cached: without a proof the signal service still does not know the signal.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        tSignalService.verifySignalReceived(ethereumChainId, address(eBridge), hash, EMPTY_PROOF);
        assertFalse(taikoBridge.isMessageReceived(sent, EMPTY_PROOF));
    }

    /// @notice The production cache path: David proves the signal to the signal service himself,
    /// which caches it, and the message is then claimed without a proof. The claim does not write
    /// the signal service either.
    function test_processMessage_EmptyProofSucceedsWhenSignalCachedBeforehand() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        vm.chainId(taikoChainId);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, EMPTY_PROOF);

        vm.prank(David);
        tSignalService.proveSignalReceived(ethereumChainId, address(eBridge), hash, proof);

        vm.expectCall(
            address(tSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.record();
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, EMPTY_PROOF);
        _assertReadButNotWritten(tSignalService);

        assertTrue(status == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice The fixture's proofs are not accepted for just anything: one is rejected until the
    /// state root it is taken against has been checkpointed, and never vouches for a message other
    /// than the one whose signal it proves.
    function test_processMessage_RevertWhen_MerkleProofDoesNotVerify() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        (ICheckpointStore.Checkpoint memory checkpoint, bytes memory proof) =
            _prove(eSignalService, _messageSignalSlot(hash));
        vm.chainId(taikoChainId);

        // No checkpoint for the proof's block yet.
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, proof);

        tSignalService.saveCheckpoint(checkpoint);

        // Altered: a larger value hashes to a message the Ethereum bridge never sent. Mutated in
        // place and restored, since a memory struct assignment would alias rather than copy.
        sent.value = 2 * VALUE;
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(sent, proof);
        sent.value = VALUE;
        _assertMessageUnprocessed(taikoBridge, sent);
        assertEq(Zachary.balance, 0);

        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, proof);
        assertTrue(status == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    // ---------------------------------------------------------------
    // recallMessage
    // ---------------------------------------------------------------

    /// @notice A recall with a merkle proof of the failure signal leaves the signal service
    /// untouched.
    function test_recallMessage_MerkleProofLeavesSignalServiceUnwritten() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        bytes memory proof = _checkpointAndProveFailureSignal(hash);

        vm.expectCall(
            address(eSignalService),
            abi.encodeCall(
                ISignalService.verifySignalReceived,
                (taikoChainId, address(taikoBridge), failureSignal, proof)
            ),
            1
        );
        vm.expectCall(
            address(eSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RECALLED);

        vm.record();
        vm.prank(Carol);
        eBridge.recallMessage(sent, proof);
        _assertReadButNotWritten(eSignalService);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);

        // Nothing was cached: without a proof the signal service still does not know the signal.
        vm.expectRevert(SignalService.SS_SIGNAL_NOT_RECEIVED.selector);
        eSignalService.verifySignalReceived(
            taikoChainId, address(taikoBridge), failureSignal, EMPTY_PROOF
        );
        assertFalse(eBridge.isMessageFailed(sent, EMPTY_PROOF));
    }

    /// @notice The production cache path for a recall: once David has proven the failure signal to
    /// the signal service, the message is recalled without a proof, again without a write.
    function test_recallMessage_EmptyProofSucceedsWhenSignalCachedBeforehand() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        bytes memory proof = _checkpointAndProveFailureSignal(hash);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        eBridge.recallMessage(sent, EMPTY_PROOF);

        vm.prank(David);
        eSignalService.proveSignalReceived(taikoChainId, address(taikoBridge), failureSignal, proof);

        vm.expectCall(
            address(eSignalService),
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            0
        );
        vm.record();
        vm.prank(Carol);
        eBridge.recallMessage(sent, EMPTY_PROOF);
        _assertReadButNotWritten(eSignalService);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Bob sends 1 ether from Ethereum to `_to` on Taiko, leaving him with no Ether. The
    /// message carries a gas limit, so a relayer may process it as well, but no fee.
    function _send(address _to) private returns (IBridge.Message memory sent_, bytes32 hash_) {
        IBridge.Message memory message = _l1ToL2Message(Bob, VALUE);
        message.to = _to;
        message.gasLimit = 1_000_000;

        vm.deal(Bob, VALUE);
        vm.prank(Bob);
        (hash_, sent_) = eBridge.sendMessage{ value: VALUE }(message);
    }

    /// @dev Bob's message fails on Taiko for good: its recipient rejects it and Bob gives up on it,
    /// which makes the Taiko bridge send the failure signal a recall on Ethereum has to verify.
    function _sendAndFailOnTaiko() private returns (IBridge.Message memory sent_, bytes32 hash_) {
        (sent_, hash_) = _send(address(rejectingRecipient));
        bytes memory proof = _checkpointAndProveMessageSignal(hash_);

        vm.chainId(taikoChainId);
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent_, proof);
        assertTrue(status == IBridge.Status.RETRIABLE);
        vm.prank(Bob);
        taikoBridge.failMessage(sent_);
        vm.chainId(ethereumChainId);
    }

    /// @dev The slot in which the Ethereum signal service holds the signal of a message sent by
    /// the Ethereum bridge.
    function _messageSignalSlot(bytes32 _hash) private view returns (bytes32) {
        return eSignalService.getSignalSlot(ethereumChainId, address(eBridge), _hash);
    }

    /// @dev Checkpoints Ethereum on the Taiko signal service and returns the proof that the
    /// Ethereum bridge sent the message.
    function _checkpointAndProveMessageSignal(bytes32 _hash) private returns (bytes memory proof_) {
        ICheckpointStore.Checkpoint memory checkpoint;
        (checkpoint, proof_) = _prove(eSignalService, _messageSignalSlot(_hash));
        tSignalService.saveCheckpoint(checkpoint);
    }

    /// @dev Checkpoints Taiko on the Ethereum signal service and returns the proof that the Taiko
    /// bridge sent the failure signal of the message.
    function _checkpointAndProveFailureSignal(bytes32 _hash) private returns (bytes memory proof_) {
        bytes32 slot = tSignalService.getSignalSlot(
            taikoChainId, address(taikoBridge), eBridge.signalForFailedMessage(_hash)
        );
        ICheckpointStore.Checkpoint memory checkpoint;
        (checkpoint, proof_) = _prove(tSignalService, slot);
        eSignalService.saveCheckpoint(checkpoint);
    }

    /// @dev Builds the merkle proof that `_remote` holds its current value in `_slot`, and the
    /// checkpoint to verify it against: the root of a state trie whose only account is `_remote`,
    /// which in turn has `_slot` as the only entry of its storage trie.
    function _prove(
        SignalService _remote,
        bytes32 _slot
    )
        private
        returns (ICheckpointStore.Checkpoint memory checkpoint_, bytes memory proof_)
    {
        address account = address(_remote);

        // Storage trie: keccak256(slot) => rlp(value).
        (bytes32 storageRoot, bytes memory storageLeaf) = _singleLeafTrie(
            keccak256(abi.encodePacked(_slot)),
            RLPWriter.writeUint(uint256(vm.load(account, _slot)))
        );

        // State trie: keccak256(address) => rlp([nonce, balance, storageRoot, codeHash]).
        bytes[] memory fields = new bytes[](4);
        fields[0] = RLPWriter.writeUint(vm.getNonce(account));
        fields[1] = RLPWriter.writeUint(account.balance);
        fields[2] = RLPWriter.writeBytes(abi.encodePacked(storageRoot));
        fields[3] = RLPWriter.writeBytes(abi.encodePacked(account.codehash));
        (bytes32 stateRoot, bytes memory accountLeaf) =
            _singleLeafTrie(keccak256(abi.encodePacked(account)), RLPWriter.writeList(fields));

        checkpoint_ = ICheckpointStore.Checkpoint({
            blockNumber: nextCheckpointBlock++,
            blockHash: keccak256(abi.encode("block", stateRoot)),
            stateRoot: stateRoot
        });

        // `chainId` and `cacheOption` are not read by the signal service and stay zero.
        ISignalService.HopProof[] memory hops = new ISignalService.HopProof[](1);
        hops[0].blockId = checkpoint_.blockNumber;
        hops[0].rootHash = stateRoot;
        hops[0].accountProof = new bytes[](1);
        hops[0].accountProof[0] = accountLeaf;
        hops[0].storageProof = new bytes[](1);
        hops[0].storageProof[0] = storageLeaf;
        proof_ = abi.encode(hops);
    }

    /// @dev A secure trie holding a single entry is one leaf node, which is also its root: the RLP
    /// list of the entry's hex-prefix encoded path and its value. The path is the whole hashed
    /// key, 64 nibbles, so its prefix byte is 0x20: a leaf with an even number of nibbles.
    /// @param _hashedKey The keccak256 hash of the entry's key.
    /// @param _value The entry's value, RLP encoded.
    /// @return root_ The root hash of the trie.
    /// @return leaf_ The trie's only node, which is the whole proof of the entry.
    function _singleLeafTrie(
        bytes32 _hashedKey,
        bytes memory _value
    )
        private
        pure
        returns (bytes32 root_, bytes memory leaf_)
    {
        bytes[] memory node = new bytes[](2);
        node[0] = RLPWriter.writeBytes(abi.encodePacked(hex"20", _hashedKey));
        node[1] = RLPWriter.writeBytes(_value);
        leaf_ = RLPWriter.writeList(node);
        root_ = keccak256(leaf_);
    }

    /// @dev Asserts that everything recorded since `vm.record()` consulted `_signalService` without
    /// writing a single one of its storage slots.
    function _assertReadButNotWritten(SignalService _signalService) private {
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(_signalService));
        assertGt(reads.length, 0, "signal service was not consulted");
        assertEq(writes.length, 0, "signal service storage was written");
    }
}
