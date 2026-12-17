// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";

/// @dev Pins the fixed staking storage that nodes read to its raw slots.
contract EtnaStakingLayoutTest is EtnaStakingTestBase {
    /// @dev K_i is the key of private key i.
    uint256 private constant _K1 = 1;

    function test_layout_TransactionsNeverWriteSnapshotWords() external {
        vm.record();
        uint256 bondId = _register(_K1, Bob, MIN_STAKE);
        _register(2, Carol, MIN_STAKE);
        _fund(Bob, 1 ether);
        vm.prank(Bob);
        staking.topUp(bondId, 1 ether);
        _setMinStake(MIN_STAKE + 1 ether);
        _requestExit(bondId);
        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.prank(Bob);
        staking.withdraw(bondId, Bob);
        (, bytes32[] memory writes) = vm.accesses(address(staking));

        assertGt(writes.length, 0, "the calls write staking storage");
        uint256 base = uint256(T);
        for (uint256 i; i < writes.length; ++i) {
            uint256 slot = uint256(writes[i]);
            assertTrue(slot != base, "snapshotHeight written");
            assertTrue(slot != base + 1, "snapshotTotalStake written");
            assertTrue(slot < base + 3 || slot > base + 258, "a snapshot seat record written");
        }
        for (uint256 offset; offset < 259; ++offset) {
            assertEq(vm.load(address(staking), bytes32(base + offset)), bytes32(0), "still zero");
        }
    }

    function test_layout_MinStakeAtTPlus400() external {
        uint256 slot = uint256(T) + 400;
        assertEq(_word(slot), MIN_STAKE, "init's value");
        _setMinStake(3 * MIN_STAKE);
        assertEq(_word(slot), 3 * MIN_STAKE, "setMinStake's value");

        vm.store(address(staking), bytes32(slot), bytes32(VP_UNIT));
        assertEq(staking.minStake(), VP_UNIT, "the view reads the word");
    }

    function _word(uint256 _slot) private view returns (uint256) {
        return uint256(vm.load(address(staking), bytes32(_slot)));
    }
}
