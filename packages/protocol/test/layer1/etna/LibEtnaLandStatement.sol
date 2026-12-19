// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";

/// @title LibEtnaLandStatement
/// @notice Rebuilds the landing hashes independently of `EtnaInbox`.
/// @dev The caller supplies every stored or immutable value, from the Inbox's getters or a model.
library LibEtnaLandStatement {
    /// @dev The L1 chain id is `block.chainid`.
    struct Context {
        address inbox;
        uint256 generation;
        bytes32 configHash;
    }

    function cutLeaf(
        uint256 _x,
        bytes32 _blockHash,
        bytes32 _cometHash
    )
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(_x, _blockHash, _cometHash));
    }

    function cutHash(bytes32[] memory _leaves) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(_leaves));
    }

    /// @dev The 15-word (480-byte) preimage; parent hashes come from `_parent`.
    function statement(
        Context memory _ctx,
        IEtnaInbox.LandInput memory _in,
        IEtnaInbox.Landing memory _parent,
        bytes32 _referenceHash,
        bytes32[] memory _blobHashes,
        bytes32 _cutHash
    )
        internal
        view
        returns (bytes memory)
    {
        return bytes.concat(
            _words0To4(_ctx, _in),
            _words5To11(_ctx, _in, _parent),
            abi.encode(_referenceHash, keccak256(abi.encodePacked(_blobHashes)), _cutHash)
        );
    }

    function _words0To4(
        Context memory _ctx,
        IEtnaInbox.LandInput memory _in
    )
        private
        view
        returns (bytes memory)
    {
        return abi.encode(
            bytes32("TAIKO_ETNA_LAND_V1"),
            block.chainid,
            _ctx.inbox,
            _ctx.generation,
            _in.parentHeight
        );
    }

    function _words5To11(
        Context memory _ctx,
        IEtnaInbox.LandInput memory _in,
        IEtnaInbox.Landing memory _parent
    )
        private
        pure
        returns (bytes memory)
    {
        return abi.encode(
            _parent.elHash,
            _parent.cometHash,
            _ctx.configHash,
            _in.lastHeight,
            _in.lastBlockHash,
            _in.lastCometHash,
            _in.lastStateRoot
        );
    }
}
