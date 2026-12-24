// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";
import { EtnaConformanceReader } from "test/shared/etna/EtnaConformanceReader.sol";
import { LibEtnaVectors } from "test/shared/etna/LibEtnaVectors.sol";

/// @title EtnaInboxConformanceTest
/// @notice Runs the Etna Inbox on the cases of the Lean model.
contract EtnaInboxConformanceTest is EtnaInboxTestBase, EtnaConformanceReader {
    /// @dev `setUp` stores [K1], which is also a case; [K2] is none, so every accepted list changes
    /// the hash.
    function test_fallbackKeys_AcceptedExactlyWhenValid() external {
        uint256[] memory pks = new uint256[](1);
        pks[0] = 2;
        EtnaInbox(inboxProxy).setFallbackKeys(_keys(pks));

        _forEachCase(
            _loadConformance("fallback_keys.json", "etna-current-fallback-keys-1"),
            ".vectors",
            _runFallbackKeysCase
        );
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _runFallbackKeysCase(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
    {
        IEtnaInbox.FallbackKey[] memory keys = _caseKeys(_j, _p, _id);
        bytes32 hashBefore = EtnaInbox(inboxProxy).fallbackKeysHash();

        (bool ok, bytes memory ret) =
            inboxProxy.call(abi.encodeCall(IEtnaInbox.setFallbackKeys, (keys)));

        assertEq(ok, LibEtnaVectors.boolAt(_j, string.concat(_p, "expect.valid")), _id);
        bytes32 hash = EtnaInbox(inboxProxy).fallbackKeysHash();
        if (ok) {
            assertNotEq(hash, hashBefore, _id);
            assertEq(hash, keccak256(_bytes(_j, _p, "expect.preimage")), _id);
        } else {
            assertEq(hash, hashBefore, _id);
            _assertErrorOfAReason(_j, _p, _id, bytes4(ret));
        }
    }

    /// @dev Each case key is `ckPrefix ‖ ckX`.
    function _caseKeys(
        string memory _j,
        string memory _p,
        string memory _id
    )
        private
        pure
        returns (IEtnaInbox.FallbackKey[] memory keys_)
    {
        bytes[] memory compressed = vm.parseJsonBytesArray(_j, string.concat(_p, "keys"));
        keys_ = new IEtnaInbox.FallbackKey[](compressed.length);
        for (uint256 i; i < keys_.length; ++i) {
            bytes memory key = compressed[i];
            assertEq(key.length, 33, _id);
            bytes32 ckX;
            assembly ("memory-safe") {
                ckX := mload(add(key, 0x21))
            }
            keys_[i] = IEtnaInbox.FallbackKey({ ckPrefix: uint8(key[0]), ckX: ckX });
        }
    }

    /// @dev The Inbox stops at the first broken condition, so its error is that of any one reason.
    function _assertErrorOfAReason(
        string memory _j,
        string memory _p,
        string memory _id,
        bytes4 _error
    )
        private
        pure
    {
        string[] memory reasons = vm.parseJsonStringArray(_j, string.concat(_p, "expect.reasons"));
        bool found;
        for (uint256 i; i < reasons.length; ++i) {
            bytes32 reason = keccak256(bytes(reasons[i]));
            if (reason == keccak256("invalid-key")) {
                found = found || _error == LibEtnaKeys.InvalidPublicKey.selector;
            } else if (
                reason == keccak256("empty") || reason == keccak256("too-many")
                    || reason == keccak256("not-ascending")
            ) {
                found = found || _error == EtnaInbox.InvalidFallbackKeys.selector;
            } else {
                revert(string.concat(_id, ": unknown reason ", reasons[i]));
            }
        }
        assertTrue(found, string.concat(_id, ": the revert has the error of no reason"));
    }
}
