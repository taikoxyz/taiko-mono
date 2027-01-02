// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/src/console2.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { DelegateController } from "src/layer2/governance/DelegateController.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import { Layer2Test } from "test/layer2/Layer2Test.sol";
import { EtnaStakingTestBase } from "test/layer2/etna/EtnaStakingTestBase.sol";
import { TestERC20 } from "test/mocks/TestERC20.sol";
import { CommonTest } from "test/shared/CommonTest.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// Two authenticated governance messages race a withdrawal. The signal service
/// assumes proof verification. The bridge, controller and staking proxy run locally.
contract WithdrawalTraceTest is Layer2Test, EtnaStakingTestBase {
    uint256 private constant EXIT = 110;
    uint256 private constant MATURITY = EXIT + WITHDRAWAL_DELAY;
    uint256 private constant UNIT = MIN_STAKE / 10;
    bytes32 private constant INCIDENT = keccak256("incident");
    address private constant DAO = address(0xDA01);
    address private constant RELAYER = address(0xDA02);
    address private constant RECIPIENT = address(0xDA03);

    Bridge private bridge;
    DelegateController private controller;
    IBridge.Message private first;
    IBridge.Message private second;

    function setUp() public override(CommonTest, EtnaStakingTestBase) {
        vm.chainId(L1_CHAIN_ID);
        // Deploy staking once the test has selected its immutable forfeit rate.
        CommonTest.setUp();
        vm.chainId(L2_CHAIN_ID);
        token = new TestERC20("Bridged Taiko Token", "TAIKO");
    }

    function setUpOnEthereum() internal override {
        register("bridge", address(0xDA04));
        taikoChainId = uint64(L2_CHAIN_ID);
    }

    function setUpOnTaiko() internal override {
        address signal =
            address(deploySignalServiceWithoutProof(address(this), address(0xDA05), deployer));
        bridge = deployBridge(
            address(new Bridge(address(resolver), signal, address(0), address(0), false))
        );
        controller = deployDelegateController(ethereumChainId, address(bridge), DAO);
    }

    function test_withdrawal1() external {
        _run(1, 2);
    }

    function test_withdrawal2() external {
        _run(4, 3);
    }

    function test_withdrawal3() external {
        _run(6, 5);
    }

    function test_withdrawal4() external {
        _run(7, 8);
    }

    function _time(uint256 height) private pure returns (uint256) {
        return 1_760_000_000 + 2 * height;
    }

    function _message(
        uint64 executionId,
        uint256 bondId
    )
        private
        view
        returns (IBridge.Message memory message)
    {
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = Controller.Action({
            target: address(staking),
            value: 0,
            data: abi.encodeCall(IEtnaStaking.forfeit, (bondId, INCIDENT, _time(MATURITY)))
        });
        message.id = executionId;
        message.from = DAO;
        message.srcOwner = DAO;
        message.srcChainId = ethereumChainId;
        message.destOwner = DAO;
        message.destChainId = taikoChainId;
        message.gasLimit = 1_000_000;
        message.to = address(controller);
        message.data = abi.encodeCall(
            DelegateController.onMessageInvocation,
            (abi.encodePacked(executionId, abi.encode(actions)))
        );
    }

    function _prepare(uint256 mode) private {
        IEtnaStaking.Config memory cfg = _config();
        cfg.forfeitBps = mode <= 4 ? 1000 : 10_000;
        staking = EtnaStaking(
            deploy(
                "",
                address(new EtnaStaking(cfg)),
                abi.encodeCall(EtnaStaking.init, (address(controller), MIN_STAKE))
            )
        );
        assertEq(staking.owner(), address(controller));
        assertEq(staking.forfeitBps(), cfg.forfeitBps);
        if (vm.envOr("ETNA_STAKING_PAUSED", false)) {
            // Start from the owner's pause, without consuming a governance message.
            vm.prank(address(controller));
            staking.pause();
            assertTrue(staking.paused());
        }
        assertFalse(bridge.paused());
        assertFalse(SignalService(address(bridge.signalService())).paused());
        vm.roll(EXIT - 1);
        vm.warp(_time(EXIT - 1));
        assertEq(_register(3, vm.addr(3), MIN_STAKE), 0);
        assertEq(_register(4, vm.addr(4), MIN_STAKE), 1);
        vm.roll(EXIT);
        vm.warp(_time(EXIT));
        _requestExit(0);
        _requestExit(1);
        first = _message(1, 1);
        second = _message(2, 0);
    }

    function _run(uint256 driven, uint256 nativeMode) private {
        if (vm.envExists("ETNA_WITHDRAW_STEPS")) {
            _prepare(driven);
            uint256[] memory inputs = vm.envOr("ETNA_WITHDRAW_STEPS", ",", new uint256[](0));
            require(inputs.length % 4 == 0, "incomplete withdrawal input");
            uint256 n;
            for (uint256 i; i < inputs.length; i += 4) {
                if (inputs[i] != driven) continue;
                require(inputs[i + 1] == ++n, "unexpected withdrawal step");
                _step(driven, n, inputs[i + 2], inputs[i + 3]);
            }
            require(n > 0, "missing withdrawal input");
            return;
        }

        _prepare(nativeMode);
        _step(nativeMode, 1, 0, 1);
        if (nativeMode == 5) {
            _step(nativeMode, 2, 0, 3);
            _step(nativeMode, 3, 1, 2);
            _step(nativeMode, 4, 1, 6);
        } else {
            _step(nativeMode, 2, 0, 2);
            _step(nativeMode, 3, 0, 3);
            uint256 slot = nativeMode == 8 ? 2 : 1;
            _step(nativeMode, 4, slot, nativeMode == 3 ? 5 : 4);
            _step(nativeMode, 5, slot, nativeMode == 3 ? 4 : 5);
        }
    }

    function _call(uint256 action) private returns (uint256) {
        if (action == 2 || action == 3) {
            IBridge.Message memory message = action == 2 ? second : first;
            vm.prank(RELAYER);
            (IBridge.Status status, IBridge.StatusReason reason) =
                bridge.processMessage(message, "");
            assertEq(uint256(bridge.messageStatus(bridge.hashMessage(message))), uint256(status));
            if (status == IBridge.Status.DONE) {
                assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
                return 1;
            }
            assertTrue(
                status == IBridge.Status.RETRIABLE
                    && reason == IBridge.StatusReason.INVOCATION_FAILED
            );
            return 2;
        }
        if (action == 4) {
            // Even when the bridge reports only B_RETRY_FAILED, the ordered
            // retry must have reached the intended staking call.
            vm.expectCall(
                address(staking),
                abi.encodeCall(IEtnaStaking.forfeit, (0, INCIDENT, _time(MATURITY)))
            );
            vm.prank(RELAYER);
            try bridge.retryMessage(second, false) {
                return 1;
            } catch (bytes memory reason) {
                assertEq(reason, abi.encodeWithSelector(Bridge.B_RETRY_FAILED.selector));
                return 3;
            }
        }
        require(action == 1 || action == 5 || action == 6, "unknown withdrawal action");
        if (action == 6) assertEq(staking.bondAt(0).effStake, 0);
        vm.prank(action == 6 ? RELAYER : vm.addr(3));
        try staking.withdraw(0, RECIPIENT) {
            return 1;
        } catch (bytes memory reason) {
            assertEq(reason, abi.encodeWithSelector(EtnaStaking.WithdrawalNotReady.selector));
            return 4;
        }
    }

    function _units(uint256 value) private pure returns (uint256) {
        require(value % UNIT == 0, "inexact stake units");
        return value / UNIT;
    }

    function _exiting(uint256 id) private returns (IEtnaStaking.Bond memory bond) {
        bond = staking.bondAt(id);
        assertEq(bond.exitHeight, EXIT);
        assertFalse(bond.holdsSeat);
        (uint8 prefix, bytes32 x) = EtnaTestKeys.fallbackKey(id + 3);
        assertEq(bond.ckPrefix, prefix);
        assertEq(bond.ckX, x);
        _assertBondForKey(vm.addr(id + 3), true, id, "registration retained");
    }

    function _step(uint256 mode, uint256 step, uint256 slot, uint256 action) private {
        uint256 height = MATURITY - 1 + slot;
        require(slot <= 2 && height >= vm.getBlockNumber(), "invalid withdrawal slot");
        vm.roll(height);
        vm.warp(_time(height));
        uint256[16] memory row;
        row[0] = mode;
        row[1] = step;
        row[2] = slot;
        row[3] = action;
        row[4] = _call(action);
        row[5] = uint256(bridge.messageStatus(bridge.hashMessage(first)));
        row[6] = uint256(bridge.messageStatus(bridge.hashMessage(second)));
        row[7] = controller.lastExecutionId();
        row[8] = _forfeited(1) ? 1 : 0;
        row[9] = _forfeited(0) ? 1 : 0;
        IEtnaStaking.Bond memory a = _exiting(0);
        IEtnaStaking.Bond memory b = _exiting(1);
        assertTrue(a.owner == address(0) || a.owner == vm.addr(3));
        assertEq(b.owner, vm.addr(4));
        row[10] = a.owner == address(0) ? 0 : 1;
        row[11] = _units(a.effStake);
        row[12] = _units(b.effStake);
        row[13] = _units(token.balanceOf(SLASH_SINK));
        row[14] = _units(token.balanceOf(RECIPIENT));
        row[15] = a.exitHeight;
        assertEq(token.totalSupply(), 2 * MIN_STAKE);
        assertEq(token.balanceOf(address(staking)), a.effStake + b.effStake);
        assertEq(row[11] + row[12] + row[13] + row[14], 20);
        console2.log(
            staking.paused() ? "WITHDRAW_PAUSED" : "WITHDRAW", vm.toString(abi.encode(row))
        );
    }
}
