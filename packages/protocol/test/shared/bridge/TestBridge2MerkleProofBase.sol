// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { SwitchableTarget, TestBridge2Base } from "./TestBridge2Base.sol";
import { RLPWriter } from "@optimism/packages/contracts-bedrock/src/libraries/rlp/RLPWriter.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @dev Two real bridges and two UNMODIFIED `SignalService` contracts that attest to each other's
/// storage, driven with real merkle proofs, checkpoints saved through `saveCheckpoint`, and the
/// production received-signal cache.
/// @dev The proofs are built here rather than captured from a chain. Each one is taken against
/// the state root of a minimal world state: the remote signal service is its only account, and
/// the proven signal slot is that account's only storage slot. A trie with a single entry is one
/// leaf node, so both the account proof and the storage proof are one node long. The slot's value,
/// and the account's nonce, balance and code hash, are read from the remote signal service as it
/// really is in the test EVM. `SignalService.t.sol` covers a multi-node proof captured on a chain.
abstract contract TestBridge2MerkleProofBase is TestBridge2Base {
    uint256 internal constant VALUE = 1 ether;

    /// @dev No proof at all, which a signal service accepts only for a cached signal.
    bytes internal constant EMPTY_PROOF = "";

    SignalService internal tSignalService;
    Bridge internal taikoBridge;

    /// @dev Rejects Ether until told otherwise, so a delivery to it can be made to fail and later
    /// to succeed.
    SwitchableTarget internal rejectingRecipient;

    /// @dev The remote block the next checkpoint is saved for.
    uint48 private nextCheckpointBlock = 100;

    /// @dev Deploys the Taiko bridge and points two unmodified signal services at each other.
    function setUpOnTaiko() internal virtual override {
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

        rejectingRecipient = new SwitchableTarget();
        rejectingRecipient.setToFail(true);
    }

    /// @dev Bob sends 1 ether from Ethereum to `_to` on Taiko, leaving him with no Ether. The
    /// message carries a gas limit, so a relayer may process it as well, but no fee.
    function _send(address _to) internal returns (IBridge.Message memory sent_, bytes32 hash_) {
        return _send(_to, 0);
    }

    /// @dev Same, with the message offering the relayer `_fee`.
    function _send(
        address _to,
        uint64 _fee
    )
        internal
        returns (IBridge.Message memory sent_, bytes32 hash_)
    {
        IBridge.Message memory message = _l1ToL2Message(Bob, VALUE);
        message.to = _to;
        message.gasLimit = 1_000_000;
        message.fee = _fee;

        vm.deal(Bob, VALUE + _fee);
        vm.prank(Bob);
        (hash_, sent_) = eBridge.sendMessage{ value: VALUE + _fee }(message);
    }

    /// @dev Bob's message fails on Taiko for good: its recipient rejects it and Bob gives up on it,
    /// which makes the Taiko bridge send the failure signal a recall on Ethereum has to verify.
    function _sendAndFailOnTaiko() internal returns (IBridge.Message memory sent_, bytes32 hash_) {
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
    function _messageSignalSlot(bytes32 _hash) internal view returns (bytes32) {
        return eSignalService.getSignalSlot(ethereumChainId, address(eBridge), _hash);
    }

    /// @dev Checkpoints Ethereum on the Taiko signal service and returns the proof that the
    /// Ethereum bridge sent the message.
    function _checkpointAndProveMessageSignal(bytes32 _hash)
        internal
        returns (bytes memory proof_)
    {
        ICheckpointStore.Checkpoint memory checkpoint;
        (checkpoint, proof_) = _prove(eSignalService, _messageSignalSlot(_hash));
        tSignalService.saveCheckpoint(checkpoint);
    }

    /// @dev Checkpoints Taiko on the Ethereum signal service and returns the proof that the Taiko
    /// bridge sent the failure signal of the message.
    function _checkpointAndProveFailureSignal(bytes32 _hash)
        internal
        returns (bytes memory proof_)
    {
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
        internal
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
}
