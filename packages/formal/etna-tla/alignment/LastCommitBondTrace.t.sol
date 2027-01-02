// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";

contract LastCommitBondTraceTest is EtnaStakingTestBase {
    function test_policy1() external {
        _trace(1);
    }

    function test_policy2() external {
        _trace(2);
    }

    function test_policy3() external {
        _trace(3);
    }

    function test_policy4() external {
        _trace(4);
    }

    function _trace(uint256 mode) private {
        uint256[] memory inputs = vm.envUint("ETNA_PARENT_COMMITS", ",");
        require(inputs.length == 40, "expected ten parent commits");
        IEtnaStaking.Config memory cfg = _config();
        if (mode != 1) cfg.missLimit = 1;
        if (mode == 3) cfg.missReleaseLimit = 1;
        staking = _deploy(cfg, VP_UNIT);
        vm.roll(41);
        uint256 amount = mode == 4 ? VP_UNIT : 1_500_000_000;
        uint256 id = _register(2, vm.addr(2), amount);
        _assertBondInSeat(0, true, id, "A");
        uint256 initial = token.balanceOf(SLASH_SINK);
        // Reuse only the registration at 41. Each schedule runs every block
        // start from 42 through the next full snapshot, including zero bits.
        uint256 prefix = vm.snapshotState();
        for (uint256 i; i < inputs.length; i += 4) {
            uint256[15] memory row;
            row[0] = mode;
            row[1] = inputs[i];
            row[2] = inputs[i + 1];
            row[3] = inputs[i + 2];
            require(
                (row[1] == 2 && row[2] == 2 && row[3] == 0)
                    || (row[1] == 3 && row[2] >= 2 && row[2] <= 4 && row[3] <= 2),
                "bad schedule"
            );
            require(inputs[i + 3] <= 1, "bad miss bitmap");
            assertEq(vm.getBlockNumber(), 41);
            for (uint256 h = 42; h <= 128; ++h) {
                uint128 bit = h == 43 ? uint128(inputs[i + 3]) : 0;
                _blockStart(0, bit);
                if (h <= 44 || h >= 127) {
                    row[4] = vm.getBlockNumber();
                    assertEq(row[4], h);
                    row[5] = bit;
                    _observe(row, id, initial, amount);
                }
            }
            assertTrue(vm.revertToState(prefix));
        }
    }

    function _observe(
        uint256[15] memory row,
        uint256 id,
        uint256 initial,
        uint256 amount
    )
        private
    {
        address owner = vm.addr(2);
        IEtnaStaking.Bond memory bond = staking.bondAt(id);
        assertEq(bond.owner, owner);
        assertEq(bond.exitHeight, NO_EXIT);
        _assertBondForKey(owner, true, id, "A");
        _assertBondInSeat(0, bond.holdsSeat, id, "A");
        if (bond.holdsSeat) assertEq(bond.seat, 0);

        row[6] = staking.missCount(0);
        row[7] = bond.holdsSeat ? 1 : 0;
        row[8] = bond.effStake;
        row[9] = token.balanceOf(SLASH_SINK) - initial;
        row[10] = uint256(_keySeatWord(owner));
        assertEq(row[10], row[7]);
        assertEq(token.balanceOf(address(staking)), row[8]);
        assertEq(row[8] + row[9], amount);

        IEtnaStaking.SeatMember[] memory members;
        (row[11], row[13], members) = staking.snapshot();
        row[12] = uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 176);
        row[14] = 0;
        if (members.length != 0) {
            assertEq(members.length, 1);
            assertEq(members[0].seat, 0);
            assertEq(members[0].ckX, bond.ckX);
            assertEq(members[0].ckPrefix, bond.ckPrefix);
            row[14] = members[0].power;
            assertGt(row[14], 0);
        }
        console2.log(string.concat("PARENT ", vm.toString(abi.encode(row))));
    }
}
