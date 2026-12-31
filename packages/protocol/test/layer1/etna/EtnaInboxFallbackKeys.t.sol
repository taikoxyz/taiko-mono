// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";

/// @title EtnaInboxFallbackKeysTest
/// @notice The Inbox's DAO fallback key set and `minTotalStake`.
/// @dev K_i is key number i; `setUp` stores [K1].
contract EtnaInboxFallbackKeysTest is EtnaInboxTestBase {
    /// @dev The literal hash of [K1].
    bytes32 private constant _HASH_K1 =
        0xac9159a759827ffb7dcb59351554925bf124a69c1264d627efd90d041e6850ac;

    /// @dev The literal hash of [K1, K2].
    bytes32 private constant _HASH_K1_K2 =
        0x32cf3ced0c3304ecfffcf4197e0771a66598f29d4bae2d061347e7330060517a;

    /// @dev The literal ABI encoding of [K1, K2].
    bytes private constant _ENCODED_K1_K2 = hex"0000000000000000000000000000000000000000000000000000000000000020"
        hex"0000000000000000000000000000000000000000000000000000000000000002"
        hex"00000000000000000000000000000001076088ce46fd506d808282df3073669b"
        hex"d86ebc0945281fe8000000000000000000000000000000000000000000000000"
        hex"00000000000000000000000000000002b5c7823c7f8516eb2876d9c291301d27"
        hex"2346fd4e75d03933000000000000000000000000000000000000000000000000";

    // ---------------------------------------------------------------
    // Both setters
    // ---------------------------------------------------------------

    function test_setters_RevertWhen_NotOwner() external {
        IEtnaInbox.FallbackKey[] memory keys = _list(2);
        vm.prank(Bob);
        vm.expectRevert("Ownable: caller is not the owner");
        _inbox().setFallbackKeys(keys);
        vm.prank(Bob);
        vm.expectRevert("Ownable: caller is not the owner");
        _inbox().setMinTotalStake(1);
        _assertDefaultsKept();
    }

    function test_setters_RevertWhen_NotInitialized() external {
        _deployFreshInbox(false);
        IEtnaInbox.FallbackKey[] memory keys = _list(2);
        vm.expectRevert(EtnaInbox.NotInitialized.selector);
        _inbox().setFallbackKeys(keys);
        vm.expectRevert(EtnaInbox.NotInitialized.selector);
        _inbox().setMinTotalStake(1);
        assertEq(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_SLOT)), 0, "slot 261");
        assertEq(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_HASH_SLOT)), 0, "slot 255");
        assertEq(vm.load(inboxProxy, bytes32(MIN_TOTAL_STAKE_SLOT)), 0, "slot 256");
    }

    function test_setters_IgnorePause() external {
        EssentialContract(inboxProxy).pause();
        assertTrue(EssentialContract(inboxProxy).paused(), "paused");
        _inbox().setFallbackKeys(_list(2));
        _inbox().setMinTotalStake(7);
        assertEq(_inbox().fallbackKeysHash(), _fallbackKeysHash(_list(2)), "keys set");
        assertEq(_inbox().minTotalStake(), 7, "minTotalStake set");
    }

    function test_setters_RevertWhen_EtherSent() external {
        vm.deal(address(this), 2);
        bytes[2] memory calls = [
            abi.encodeCall(IEtnaInbox.setFallbackKeys, (_list(2))),
            abi.encodeCall(IEtnaInbox.setMinTotalStake, (1))
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = inboxProxy.call{ value: 1 }(calls[i]);
            assertFalse(ok, "payable setter");
            assertEq(ret.length, 0, "the nonpayable check");
        }
        assertEq(inboxProxy.balance, 0, "no ETH kept");
        _assertDefaultsKept();

        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = inboxProxy.call(calls[i]);
            assertTrue(ok, "the same call without ETH");
        }
        assertEq(_inbox().minTotalStake(), 1, "set without ETH");
    }

    // ---------------------------------------------------------------
    // The key list
    // ---------------------------------------------------------------

    /// @dev Compares the calldata, the event, the getters and the storage with literals.
    function test_setFallbackKeys_EncodesTheListAsTheLiterals() external {
        assertEq(_inbox().fallbackKeysHash(), _HASH_K1, "hash of [K1]");

        vm.recordLogs();
        (bool ok, bytes memory ret) = inboxProxy.call(bytes.concat(hex"6ed296e5", _ENCODED_K1_K2));
        assertTrue(ok, "setFallbackKeys((bytes32,bytes8)[])");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].emitter, inboxProxy, "the Inbox's event");
        assertEq(logs[0].topics.length, 2, "one indexed value");
        assertEq(
            logs[0].topics[0],
            0xc1dcef3b1866089d7214c51b98960e5f942afdbc651b036e49c682e586ea4c30,
            "FallbackKeysUpdated(bytes32,(bytes32,bytes8)[])"
        );
        assertEq(logs[0].topics[1], _HASH_K1_K2, "the event's hash");
        assertEq(logs[0].data, _ENCODED_K1_K2, "the event's list");

        assertEq(_inbox().fallbackKeysHash(), _HASH_K1_K2, "hash of [K1, K2]");
        (, ret) = inboxProxy.staticcall(abi.encodeCall(IEtnaInbox.getFallbackKeys, ()));
        assertEq(ret, _ENCODED_K1_K2, "getFallbackKeys()");

        assertEq(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_SLOT)), bytes32(uint256(2)), "slot 261");
        bytes32[4] memory words = [
            bytes32(0x00000000000000000000000000000001076088ce46fd506d808282df3073669b),
            0x000000000000000000000000000000000000000000000000d86ebc0945281fe8,
            0x00000000000000000000000000000002b5c7823c7f8516eb2876d9c291301d27,
            0x0000000000000000000000000000000000000000000000002346fd4e75d03933
        ];
        uint256 base = uint256(keccak256(abi.encode(FALLBACK_KEYS_SLOT)));
        for (uint256 i; i < words.length; ++i) {
            assertEq(vm.load(inboxProxy, bytes32(base + i)), words[i], "stored word");
        }
    }

    function test_setFallbackKeys_Accepts1And128Keys() external {
        _assertAccepted(_sortedKeys(128));
        _assertAccepted(_sortedKeys(1));
    }

    function test_setFallbackKeys_RevertWhen_0Or129Keys() external {
        _assertRefused(_sortedKeys(0));
        _assertRefused(_sortedKeys(129));
    }

    function test_setFallbackKeys_RevertWhen_KeyIsZero() external {
        _assertRefused(new IEtnaInbox.FallbackKey[](1));
        _assertRefused(_pair(0, 0, 1, 1));
    }

    function test_setFallbackKeys_AcceptsZeroHeadWithNonzeroTail() external {
        _assertAccepted(_pair(0, 1, 0, 2));
    }

    function test_setFallbackKeys_RevertWhen_KeyIsDuplicate() external {
        _assertRefused(_pair(1, 1, 1, 1));
    }

    function test_setFallbackKeys_RevertWhen_HeadsDescend() external {
        _assertRefused(_pair(2, 1, 1, 1));
        _assertRefused(_pair(2, 1, 1, 2));
    }

    function test_setFallbackKeys_AcceptsEqualHeadsWithAscendingTails() external {
        _assertAccepted(_pair(1, 1, 1, 2));
    }

    function test_setFallbackKeys_RevertWhen_HeadsAreEqualAndTailsDescend() external {
        _assertRefused(_pair(1, 2, 1, 1));
    }

    function test_setFallbackKeys_AcceptsAscendingHeadsWithDescendingTails() external {
        _assertAccepted(_pair(1, 2, 2, 1));
    }

    function test_setFallbackKeys_RevertWhen_NonzeroBytesFollowTheTail() external {
        bytes memory data = abi.encodeCall(IEtnaInbox.setFallbackKeys, (_list(2)));
        for (uint256 i = data.length - 24; i < data.length; ++i) {
            data[i] = 0x01;
            (bool ok, bytes memory ret) = inboxProxy.call(data);
            assertFalse(ok, "a nonzero byte after the tail");
            assertEq(ret.length, 0, "the ABI decoder's check");
            data[i] = 0x00;
        }
        _assertDefaultsKept();

        (bool accepted,) = inboxProxy.call(data);
        assertTrue(accepted, "the same calldata with zero bytes");
    }

    // ---------------------------------------------------------------
    // The generation record's fourth word
    // ---------------------------------------------------------------

    function test_recover_RecordsTheFallbackKeysHashAtExecution() external {
        bytes32 hash = _recoverAfterSettingK2();

        assertEq(hash, _fallbackKeysHash(_list(2)), "hash of [K2]");
        IEtnaInbox.Generation memory record = _generationRecord(1);
        assertEq(record.startHeight, 0, "generations(1).startHeight");
        assertEq(record.l1BlockNumber, block.number, "generations(1).l1BlockNumber");
        assertEq(record.l1Timestamp, block.timestamp, "generations(1).l1Timestamp");
        assertEq(record.fallbackKeysHash, hash, "generations(1).fallbackKeysHash");
        assertEq(_generationWord(1, 3), hash, "generations(1) fourth word");
        assertEq(_generationRecord(0).fallbackKeysHash, _HASH_K1, "generations(0) keeps [K1]");
    }

    function test_generation_UnchangedByLaterSetFallbackKeys() external {
        _recoverAfterSettingK2();
        bytes32[8] memory before;
        for (uint256 w; w < 4; ++w) {
            before[w] = _generationWord(0, w);
            before[4 + w] = _generationWord(1, w);
        }

        _inbox().setFallbackKeys(_list(3));

        assertEq(_inbox().fallbackKeysHash(), _fallbackKeysHash(_list(3)), "slot 255 moved on");
        for (uint256 w; w < 4; ++w) {
            assertEq(_generationWord(0, w), before[w], "generations(0) unchanged");
            assertEq(_generationWord(1, w), before[4 + w], "generations(1) unchanged");
        }
        assertEq(_generationRecord(1).fallbackKeysHash, _fallbackKeysHash(_list(2)), "[K2] kept");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Sets [K2], then recovers at c = 0; returns the hash of [K2].
    function _recoverAfterSettingK2() private returns (bytes32 hash_) {
        _inbox().setFallbackKeys(_list(2));
        hash_ = _inbox().fallbackKeysHash();

        vm.expectEmit(inboxProxy);
        emit IEtnaInbox.Recovered(1, 0);
        _inbox().recover(0, 0, type(uint256).max, 0);
    }

    function _assertAccepted(IEtnaInbox.FallbackKey[] memory _keys) private {
        _inbox().setFallbackKeys(_keys);
        _assertStoredList(_keys);
        assertEq(_inbox().fallbackKeysHash(), _fallbackKeysHash(_keys), "hash of the list");
    }

    /// @dev Checks on a new Inbox that `activate` and then `setFallbackKeys` refuse `_keys`.
    function _assertRefused(IEtnaInbox.FallbackKey[] memory _keys) private {
        _deployFreshInbox(false);
        IEtnaInbox.InitParams memory params = _defaultInitParams();
        params.fallbackKeys = _keys;
        vm.expectRevert(EtnaInbox.InvalidFallbackKeys.selector);
        _inbox().activate(params);

        _inbox().activate(_defaultInitParams());
        vm.expectRevert(EtnaInbox.InvalidFallbackKeys.selector);
        _inbox().setFallbackKeys(_keys);
        _assertDefaultsKept();
    }

    /// @dev Checks the getter and the raw words: two per key from keccak256(261), the head and then
    /// the tail in the low 8 bytes.
    function _assertStoredList(IEtnaInbox.FallbackKey[] memory _keys) private view {
        IEtnaInbox.FallbackKey[] memory stored = _inbox().getFallbackKeys();
        assertEq(stored.length, _keys.length, "getFallbackKeys() length");
        assertEq(
            uint256(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_SLOT))), _keys.length, "slot 261"
        );
        uint256 base = uint256(keccak256(abi.encode(FALLBACK_KEYS_SLOT)));
        for (uint256 i; i < _keys.length; ++i) {
            assertEq(stored[i].ckHead, _keys[i].ckHead, "getFallbackKeys() head");
            assertEq(stored[i].ckTail, _keys[i].ckTail, "getFallbackKeys() tail");
            assertEq(vm.load(inboxProxy, bytes32(base + 2 * i)), _keys[i].ckHead, "stored head");
            assertEq(
                uint256(vm.load(inboxProxy, bytes32(base + 2 * i + 1))),
                uint64(_keys[i].ckTail),
                "stored tail word"
            );
        }
    }

    function _assertDefaultsKept() private view {
        assertEq(_inbox().fallbackKeysHash(), _HASH_K1, "fallback keys kept");
        _assertStoredList(_defaultFallbackKeys());
        assertEq(_inbox().minTotalStake(), MIN_TOTAL_STAKE, "minTotalStake kept");
    }

    function _generationWord(
        uint256 _generation,
        uint256 _word
    )
        private
        view
        returns (bytes32)
    {
        return vm.load(
            inboxProxy,
            bytes32(uint256(keccak256(abi.encode(_generation, GENERATIONS_SLOT))) + _word)
        );
    }

    function _list(uint256 _a) private pure returns (IEtnaInbox.FallbackKey[] memory) {
        uint256[] memory pks = new uint256[](1);
        pks[0] = _a;
        return _keys(pks);
    }

    function _pair(
        uint256 _headA,
        uint64 _tailA,
        uint256 _headB,
        uint64 _tailB
    )
        private
        pure
        returns (IEtnaInbox.FallbackKey[] memory keys_)
    {
        keys_ = new IEtnaInbox.FallbackKey[](2);
        keys_[0] = IEtnaInbox.FallbackKey(bytes32(_headA), bytes8(_tailA));
        keys_[1] = IEtnaInbox.FallbackKey(bytes32(_headB), bytes8(_tailB));
    }

    function _inbox() private view returns (EtnaInbox) {
        return EtnaInbox(inboxProxy);
    }
}
