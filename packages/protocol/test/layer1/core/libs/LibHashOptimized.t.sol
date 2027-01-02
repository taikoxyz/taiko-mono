// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/src/Test.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { LibHashOptimized } from "src/layer1/core/libs/LibHashOptimized.sol";

contract LibHashOptimizedTest is Test {
    function testFuzz_hashCommitment_EqualsKeccakAbiEncode(IInbox.Commitment memory commitment)
        public
        pure
    {
        bytes32 expected = keccak256(abi.encode(commitment));
        bytes32 actual = LibHashOptimized.hashCommitment(commitment);
        assertEq(actual, expected, "hashCommitment mismatch");
    }

    function test_hashCommitment_EmptyTransitions() public pure {
        IInbox.Commitment memory commitment;
        assertEq(LibHashOptimized.hashCommitment(commitment), keccak256(abi.encode(commitment)));
    }
}
