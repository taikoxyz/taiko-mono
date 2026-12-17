// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";

/// @title EtnaInboxFallbackKeysTest
/// @notice The Inbox's DAO fallback key set and `minTotalStake`.
/// @dev K_i is the compressed key of private key i; `setUp` stores [K1].
contract EtnaInboxFallbackKeysTest is EtnaInboxTestBase {
    /// @dev The spec's literal hash of [K1].
    bytes32 private constant _HASH_K1 =
        0x9dd1f7298a08cbe8d9579af09f0c713fc35137e6c534a74f8c439b63252f046f;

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
        EssentialContract(inboxProxy).upgradeTo(address(inboxImpl));
        IEtnaInbox.FallbackKey[] memory keys = _list(2);
        vm.expectRevert(IEtnaInbox.NotInitialized.selector);
        _inbox().setFallbackKeys(keys);
        vm.expectRevert(IEtnaInbox.NotInitialized.selector);
        _inbox().setMinTotalStake(1);
        assertEq(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_SLOT)), 0, "slot 275");
        assertEq(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_HASH_SLOT)), 0, "slot 278");
        assertEq(vm.load(inboxProxy, bytes32(MIN_TOTAL_STAKE_SLOT)), 0, "slot 279");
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

        assertEq(_inbox().fallbackKeysHash(), _fallbackKeysHash(_list(3)), "slot 278 moved on");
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
        emit IEtnaInbox.Recovered(1, 0, block.number, block.timestamp, hash_);
        _inbox().recover(0, 0, 0, type(uint256).max, 0);
    }

    /// @dev Checks the getter and the raw words: two per key from keccak256(275).
    function _assertStoredList(IEtnaInbox.FallbackKey[] memory _keys) private view {
        IEtnaInbox.FallbackKey[] memory stored = _inbox().getFallbackKeys();
        assertEq(stored.length, _keys.length, "getFallbackKeys() length");
        assertEq(
            uint256(vm.load(inboxProxy, bytes32(FALLBACK_KEYS_SLOT))), _keys.length, "slot 275"
        );
        uint256 base = uint256(keccak256(abi.encode(FALLBACK_KEYS_SLOT)));
        for (uint256 i; i < _keys.length; ++i) {
            assertEq(stored[i].ckPrefix, _keys[i].ckPrefix, "getFallbackKeys() prefix");
            assertEq(stored[i].ckX, _keys[i].ckX, "getFallbackKeys() X");
            assertEq(
                uint256(vm.load(inboxProxy, bytes32(base + 2 * i))),
                _keys[i].ckPrefix,
                "stored prefix word"
            );
            assertEq(vm.load(inboxProxy, bytes32(base + 2 * i + 1)), _keys[i].ckX, "stored X");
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

    function _list(uint256 _a) private returns (IEtnaInbox.FallbackKey[] memory) {
        uint256[] memory pks = new uint256[](1);
        pks[0] = _a;
        return _keys(pks);
    }

    function _inbox() private view returns (EtnaInbox) {
        return EtnaInbox(inboxProxy);
    }
}
