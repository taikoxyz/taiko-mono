// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/src/Test.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { LibBlobs } from "src/layer1/core/libs/LibBlobs.sol";
import { LibCodec } from "src/layer1/core/libs/LibCodec.sol";

contract LibCodecTest is Test {
    function test_encode_decode_proposeInput_boundaryValues() public pure {
        IInbox.ProposeInput memory input = IInbox.ProposeInput({
            deadline: type(uint48).max,
            blobReference: LibBlobs.BlobReference({
                blobStartIndex: type(uint16).max,
                numBlobs: type(uint16).max,
                offset: type(uint24).max
            }),
            numForcedInclusions: type(uint16).max
        });

        bytes memory encoded = LibCodec.encodeProposeInput(input);
        IInbox.ProposeInput memory decoded = LibCodec.decodeProposeInput(encoded);

        assertEq(decoded.deadline, input.deadline, "max deadline");
        assertEq(
            decoded.blobReference.blobStartIndex, input.blobReference.blobStartIndex, "max start"
        );
        assertEq(decoded.blobReference.numBlobs, input.blobReference.numBlobs, "max numBlobs");
        assertEq(decoded.blobReference.offset, input.blobReference.offset, "max offset");
        assertEq(decoded.numForcedInclusions, input.numForcedInclusions, "max forced");
    }

    function testFuzz_encodeDecodeProposeInput_PreservesFields(IInbox.ProposeInput memory input)
        public
        pure
    {
        bytes memory encoded = LibCodec.encodeProposeInput(input);
        assertEq(encoded.length, 15, "encoded length");
        assertEq(abi.encode(LibCodec.decodeProposeInput(encoded)), abi.encode(input));
    }

    function test_encode_decode_proveInput_emptyProposals() public pure {
        IInbox.Transition[] memory transitions = new IInbox.Transition[](0);

        IInbox.ProveInput memory input = IInbox.ProveInput({
            commitment: IInbox.Commitment({
                firstProposalId: 10,
                firstProposalParentBlockHash: bytes32(uint256(123)),
                lastProposalHash: bytes32(uint256(456)),
                actualProver: address(0xDEAD),
                endBlockNumber: 9999,
                endStateRoot: bytes32(uint256(789)),
                transitions: transitions
            })
        });

        bytes memory encoded = LibCodec.encodeProveInput(input);
        IInbox.ProveInput memory decoded = LibCodec.decodeProveInput(encoded);

        assertEq(
            decoded.commitment.firstProposalId, input.commitment.firstProposalId, "firstProposalId"
        );
        assertEq(decoded.commitment.transitions.length, 0, "empty transitions");
    }

    function testFuzz_encodeDecodeProveInput_PreservesFields(IInbox.ProveInput memory input)
        public
        pure
    {
        bytes memory encoded = LibCodec.encodeProveInput(input);
        assertEq(abi.encode(LibCodec.decodeProveInput(encoded)), abi.encode(input));
    }
}
