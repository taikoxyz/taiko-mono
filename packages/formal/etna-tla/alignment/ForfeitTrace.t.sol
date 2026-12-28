// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/src/console2.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";

contract ForfeitTraceTest is EtnaStakingTestBase {
    uint256 private constant MILLI = VP_UNIT / 10;
    bytes32 private constant INCIDENT = keccak256("incident");
    uint256 private principal = 2000 * MILLI;

    error PayoutUnavailable();

    function _minStake() internal pure override returns (uint256) {
        return 100 * VP_UNIT;
    }

    function test_forfeit45() external {
        _trace(45);
    }

    function test_forfeit46() external {
        _trace(46);
    }

    function test_forfeit47() external {
        _trace(47);
    }

    function test_forfeit48() external {
        _trace(48);
    }

    function test_forfeit49() external {
        _trace(49);
    }

    function test_forfeit50() external {
        _trace(50);
    }

    function test_forfeit51() external {
        _trace(51);
    }

    function test_forfeit52() external {
        _trace(52);
    }

    function _actions(uint256 mode) private view returns (uint256[133] memory actions) {
        // Observations at 254..386. Inputs contain calls only.
        if (vm.envExists("ETNA_FORFEIT_STEPS")) {
            uint256[] memory steps = vm.envOr("ETNA_FORFEIT_STEPS", ",", new uint256[](0));
            require(steps.length % 3 == 0, "incomplete forfeit step");
            uint256 n;
            for (uint256 i; i < steps.length; i += 3) {
                if (steps[i] != mode) continue;
                require(steps[i + 1] == 254 + n, "unexpected height");
                actions[n++] = steps[i + 2];
            }
            require(n == actions.length, "missing forfeit steps");
        } else {
            // Repeat the same authorization in the following block. For mode
            // 47 this puts the first call at its deadline and the replay past it.
            uint256 first = mode == 45 || mode == 50 || mode == 52 ? 255 : mode == 47 ? 257 : 256;
            actions[first - 254] = 1;
            actions[first + 1 - 254] = 1;
            if (mode == 48) actions[1] = 2;
            if (mode == 49) actions[1] = 3;
            if (mode == 50) actions[0] = 4;
            if (mode == 51 || mode == 52) actions[first - 255] = 5;
        }
    }

    function _time(uint256 h) private pure returns (uint256) {
        return 1_760_000_000 + 2 * h;
    }

    function _trace(uint256 mode) private {
        uint256[133] memory actions = _actions(mode);
        vm.roll(127);
        vm.warp(_time(127));
        for (uint256 pk = 3; pk <= 6; ++pk) {
            assertEq(_register(pk, vm.addr(pk), 2000 * MILLI), pk - 3);
        }
        uint256 n;
        for (uint256 h = 128; h <= 386; ++h) {
            vm.warp(_time(h));
            _blockStart(0, 0);
            if (h < 254) continue;
            assertEq(vm.getBlockNumber(), h);
            uint256 action = actions[n++];
            uint256 outcome = _call(action);
            // Give each raw snapshot dump its own memory frame.
            this.observe(mode, h, action, outcome);
        }
        assertEq(n, actions.length);
    }

    function _call(uint256 action) private returns (uint256) {
        if (action == 0) return 0;
        if (action == 2) {
            _requestExit(3);
            return 4;
        }
        if (action == 4) {
            address owner = vm.addr(6);
            _fund(owner, 500 * MILLI);
            vm.prank(owner);
            staking.topUp(3, 500 * MILLI);
            principal += 500 * MILLI;
            return 5;
        }
        if (action == 5) {
            // Only the final token transfer fails. Read the bond again after rollback.
            bytes memory transfer = abi.encodeCall(IERC20.transfer, (SLASH_SINK, 200 * MILLI));
            bytes memory reason = abi.encodeWithSelector(PayoutUnavailable.selector);
            vm.expectCall(address(token), transfer);
            vm.mockCallRevert(address(token), transfer, reason);
            vm.prank(STAKING_OWNER);
            (bool ok, bytes memory result) = address(staking)
                .call(abi.encodeCall(IEtnaStaking.forfeit, (3, INCIDENT, _time(257))));
            vm.clearMockedCalls();
            assertFalse(ok);
            assertEq(result, reason);
            return 6;
        }
        require(action == 1 || action == 3, "unknown forfeit action");
        vm.prank(STAKING_OWNER);
        try staking.forfeit(3, INCIDENT, _time(action == 1 ? 257 : 254)) {
            return 1;
        } catch (bytes memory reason) {
            require(reason.length == 4, "unexpected forfeit revert");
            if (bytes4(reason) == EtnaStaking.AlreadyForfeited.selector) return 2;
            if (bytes4(reason) == EtnaStaking.AuthorizationExpired.selector) return 3;
            revert("unexpected forfeit error");
        }
    }

    function observe(uint256 mode, uint256 h, uint256 action, uint256 outcome) external {
        IEtnaStaking.Bond memory bond = staking.bondAt(3);
        uint256 paid = token.balanceOf(SLASH_SINK);
        assertEq(bond.effStake + paid, principal);
        assertEq(token.balanceOf(address(staking)), 6000 * MILLI + bond.effStake);
        assertEq(bond.effStake % MILLI, 0);
        assertEq(paid % MILLI, 0);
        assertEq(bond.owner, vm.addr(6));
        assertEq(bond.seat, bond.holdsSeat ? 3 : 0);
        _assertBondForKey(bond.owner, true, 3, "registration");
        _assertBondInSeat(3, bond.holdsSeat, bond.holdsSeat ? 3 : 0, "seat");
        uint256 packed = uint256(vm.load(address(staking), bytes32(uint256(T) + 398)));
        assertEq(uint128(packed), bond.holdsSeat ? 15 : 7);
        bytes32[258] memory words;
        for (uint256 i; i < words.length; ++i) {
            words[i] = vm.load(address(staking), bytes32(uint256(T) + (i < 2 ? i : i + 1)));
        }
        assertEq(uint256(words[1]) % MILLI, 0);
        uint256[13] memory row;
        row[0] = mode;
        row[1] = h;
        row[2] = action;
        row[3] = outcome;
        row[4] = _forfeited(3) ? 1 : 0;
        row[5] = bond.exitHeight == NO_EXIT ? 0 : bond.exitHeight;
        row[6] = bond.holdsSeat ? 1 : 0;
        row[7] = bond.effStake / MILLI;
        row[8] = paid / MILLI;
        row[9] = uint256(_keySeatWord(bond.owner));
        assertEq(row[9], bond.holdsSeat ? 769 : 0);
        row[10] = uint256(words[0]);
        row[11] = uint48(packed >> 176);
        row[12] = uint256(words[1]) / MILLI;
        console2.log(string.concat("FORFEIT ", vm.toString(abi.encode(row))));
        console2.log(
            string.concat(
                "SNAP ",
                vm.toString(mode),
                " ",
                vm.toString(h),
                " 1 ",
                vm.toString(row[11]),
                " ",
                vm.toString(T),
                " ",
                vm.toString(abi.encode(words))
            )
        );
    }
}
