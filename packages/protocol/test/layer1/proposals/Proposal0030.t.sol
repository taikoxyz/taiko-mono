// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Proposal0030AHarness,
    Proposal0030BHarness,
    Proposal0030CHarness,
    Proposal0030HarnessBase
} from "./Proposal0030Harness.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "script/layer1/proposals/Proposal0030Tokens.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";

/// @notice Pins Proposal0030's three parts without an RPC: which proxies each part upgrades, how
/// every action is encoded, how the L2 batch is wrapped, and the payload sizes and gas limits the
/// gas analysis in Proposal0030.md rests on. `Proposal0030Fork.t.sol` rehearses the same parts
/// against live state.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030Test is Test {
    // EIP-7825 caps every transaction at 2^24 gas.
    uint256 private constant _TX_GAS_CAP = 16_777_216;

    // The largest payload a part's single Aragon action may carry. `Multisig.execute` stores the
    // payload a second time in one transaction; measured on a mainnet fork at about 610 gas per
    // byte for these payloads (Proposal0030.md), so 15,000 bytes is about 9,200,000 gas, 55% of
    // the cap.
    uint256 private constant _MAX_DAO_ACTION_BYTES = 15_000;

    // Taiko tokens the vault did not deploy, which no part may touch.
    address private constant _L2_NATIVE_USDC = 0x07d83526730c7438048D55A4fc0b850e2aaB6f0b;
    address private constant _L2_BRIDGED_TAIKO = 0xA9d23408b9bA935c230493c40C73824Df71A0975;

    // Cold-state gas of each part's L2 actions, measured by `test_l2_gas_part*` in
    // `Proposal0030Fork.t.sol` (Taiko block 14,770,690) and rounded up.
    uint256 private constant _L2_GAS_A = 400_000;
    uint256 private constant _L2_GAS_B = 1_600_000;
    uint256 private constant _L2_GAS_C = 1_250_000;

    // The most invocation gas a relayer can forward under the cap with a real proof, per
    // Proposal0027.md.
    uint256 private constant _RELAYER_INVOCATION_CEILING = 15_600_000;

    Proposal0030AHarness private a;
    Proposal0030BHarness private b;
    Proposal0030CHarness private c;

    function setUp() external {
        a = new Proposal0030AHarness();
        b = new Proposal0030BHarness();
        c = new Proposal0030CHarness();
    }

    // ---------------------------------------------------------------
    // Token lists
    // ---------------------------------------------------------------

    function test_tokenLists_haveTheEnumeratedSizes() external pure {
        assertEq(Tokens.l1Erc20V1().length, 4);
        assertEq(Tokens.l1Erc20V2().length, 9);
        assertEq(Tokens.l1Erc721().length, 9);
        assertEq(Tokens.l2Erc20V1().length, 15);
        assertEq(Tokens.l2Erc20V2().length, 17);
        assertEq(Tokens.l2Erc721().length, 61);
        assertEq(Tokens.l2Erc1155().length, 19);
    }

    function test_tokenLists_areDisjointAndExcludeNonVaultTokens() external pure {
        address[] memory all = _allListed();
        assertEq(all.length, 134);
        for (uint256 i; i < all.length; ++i) {
            assertTrue(all[i] != address(0), "zero address listed");
            assertTrue(all[i] != _L2_NATIVE_USDC, "native USDC listed");
            assertTrue(all[i] != _L2_BRIDGED_TAIKO, "bridged TAIKO listed");
            for (uint256 j = i + 1; j < all.length; ++j) {
                assertTrue(all[i] != all[j], string.concat("listed twice: ", vm.toString(all[i])));
            }
        }
    }

    // ---------------------------------------------------------------
    // Coverage and encoding
    // ---------------------------------------------------------------

    /// @notice The three parts together upgrade every listed proxy exactly once, each on its own
    /// chain, to the implementation of its standard, with `init2()` exactly for the version-1
    /// ERC20 proxies.
    function test_parts_upgradeEveryListedProxyOnceWithTheRightCall() external view {
        Proposal0030Base.Implementations memory l1 = _impls(0x10);
        Proposal0030Base.Implementations memory l2 = _impls(0x20);

        Controller.Action[] memory l1Actions = a.exposedBuildL1Actions(l1);
        _assertUpgradeCalls(l1Actions, 0, Tokens.l1Erc20V1(), l1.bridgedErc20, true);
        _assertUpgradeCalls(l1Actions, 4, Tokens.l1Erc20V2(), l1.bridgedErc20, false);
        _assertUpgradeCalls(l1Actions, 13, Tokens.l1Erc721(), l1.bridgedErc721, false);
        assertEq(l1Actions.length, 22);

        assertEq(b.exposedBuildL1Actions(l1).length, 0, "part B has L1 actions");
        assertEq(c.exposedBuildL1Actions(l1).length, 0, "part C has L1 actions");

        (,, Controller.Action[] memory l2A) = a.exposedBuildL2Actions(l2);
        _assertUpgradeCalls(l2A, 0, Tokens.l2Erc1155(), l2.bridgedErc1155, false);
        assertEq(l2A.length, 19);

        (,, Controller.Action[] memory l2B) = b.exposedBuildL2Actions(l2);
        _assertUpgradeCalls(l2B, 0, Tokens.l2Erc20V1(), l2.bridgedErc20, true);
        _assertUpgradeCalls(l2B, 15, Tokens.l2Erc20V2(), l2.bridgedErc20, false);
        assertEq(l2B.length, 32);

        (,, Controller.Action[] memory l2C) = c.exposedBuildL2Actions(l2);
        _assertUpgradeCalls(l2C, 0, Tokens.l2Erc721(), l2.bridgedErc721, false);
        assertEq(l2C.length, 61);

        assertEq(l1Actions.length + l2A.length + l2B.length + l2C.length, _allListed().length);
    }

    /// @notice Each part is what `BuildProposal` submits: its L1 actions, then one `sendMessage`
    /// from the DAO controller to the DelegateController, unordered (execution id 0), carrying no
    /// value or fee, relayable by anyone and processable by the permissionless executor.
    function test_parts_wrapTheL2BatchInOneUnorderedMessage() external view {
        Proposal0030Base.Implementations memory l1 = _impls(0x10);
        Proposal0030Base.Implementations memory l2 = _impls(0x20);
        Proposal0030HarnessBase[3] memory parts =
            [Proposal0030HarnessBase(a), Proposal0030HarnessBase(b), Proposal0030HarnessBase(c)];
        uint256[3] memory l1Counts = [uint256(22), 0, 0];

        for (uint256 p; p < parts.length; ++p) {
            Controller.Action[] memory all = parts[p].exposedBuildAllActions(l1, l2);
            assertEq(all.length, l1Counts[p] + 1);

            Controller.Action memory send = all[all.length - 1];
            assertEq(send.target, L1.BRIDGE);
            assertEq(send.value, 0);
            assertEq(
                send.data, abi.encodeCall(IBridge.sendMessage, (parts[p].exposedBuildL2Message(l2)))
            );

            IBridge.Message memory m = parts[p].exposedBuildL2Message(l2);
            (uint64 executionId, uint32 gasLimit, Controller.Action[] memory l2Actions) =
                parts[p].exposedBuildL2Actions(l2);
            assertEq(executionId, 0, "ordered execution id");
            assertEq(m.srcOwner, L1.DAO_CONTROLLER);
            assertEq(m.destOwner, L2.PERMISSIONLESS_EXECUTOR);
            assertEq(m.destChainId, 167_000);
            assertEq(m.to, L2.DELEGATE_CONTROLLER);
            assertEq(m.gasLimit, gasLimit);
            assertEq(m.value, 0);
            assertEq(m.fee, 0);
            assertEq(
                m.data,
                abi.encodeCall(
                    IMessageInvocable.onMessageInvocation,
                    (abi.encodePacked(uint64(0), abi.encode(l2Actions)))
                )
            );
        }
    }

    // ---------------------------------------------------------------
    // Placeholders
    // ---------------------------------------------------------------

    /// @notice No part can be generated while an implementation of its chain is a placeholder.
    function test_RevertWhen_AnImplementationIsMissing() external {
        Proposal0030Base.Implementations memory ok = _impls(0x10);
        Proposal0030Base.Implementations[3] memory missing = [ok, ok, ok];
        missing[0].bridgedErc20 = address(0);
        missing[1].bridgedErc721 = address(0);
        missing[2].bridgedErc1155 = address(0);

        for (uint256 i; i < missing.length; ++i) {
            vm.expectRevert(Proposal0030Base.ImplementationNotDeployed.selector);
            a.exposedBuildL1Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ImplementationNotDeployed.selector);
            a.exposedBuildL2Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ImplementationNotDeployed.selector);
            b.exposedBuildL2Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ImplementationNotDeployed.selector);
            c.exposedBuildL2Actions(missing[i]);
        }
    }

    // ---------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------

    /// @notice The payload each part's Aragon proposal stores. Sizes do not depend on the
    /// implementation addresses. A change that grows a part past the limit needs the Aragon flow
    /// re-measured (Proposal0030.md) before it is trusted.
    function test_daoActionPayloads_stayWellUnderTheTransactionGasCap() external view {
        Proposal0030Base.Implementations memory l1 = _impls(0x10);
        Proposal0030Base.Implementations memory l2 = _impls(0x20);

        assertEq(a.exposedDaoActionData(l1, l2).length, 10_500, "part A payload moved");
        assertEq(b.exposedDaoActionData(l1, l2).length, 9540, "part B payload moved");
        assertEq(c.exposedDaoActionData(l1, l2).length, 14_596, "part C payload moved");

        assertLe(a.exposedDaoActionData(l1, l2).length, _MAX_DAO_ACTION_BYTES);
        assertLe(b.exposedDaoActionData(l1, l2).length, _MAX_DAO_ACTION_BYTES);
        assertLe(c.exposedDaoActionData(l1, l2).length, _MAX_DAO_ACTION_BYTES);
    }

    /// @notice Each message's invocation budget, its gas limit minus the bridge's own minimum,
    /// covers at least twice the measured cost of its batch, and stays forwardable by a relayer
    /// under the cap.
    function test_l2GasLimits_coverTheMeasuredBatchesTwiceAndStayRelayable() external view {
        _assertL2Budget(a, 4420, _L2_GAS_A);
        _assertL2Budget(b, 8772, _L2_GAS_B);
        _assertL2Budget(c, 13_828, _L2_GAS_C);
    }

    // ---------------------------------------------------------------
    // Action files
    // ---------------------------------------------------------------

    /// @dev Each `Proposal0030x.action.md` is the payload the DAO executes, generated out of band
    /// by `P=0030x pnpm proposal`. This compares the committed calldata against what the part
    /// builds now. Skipped while the implementations are placeholders: no action file can exist
    /// before them, and `test_RevertWhen_AnImplementationIsMissing` pins that phase.
    function test_actionFilesMatchTheBuiltCalldata() external {
        if (_placeholdersPending()) {
            vm.skip(true, "Proposal0030 implementations are not deployed yet");
            return;
        }
        _assertActionFile("A", a);
        _assertActionFile("B", b);
        _assertActionFile("C", c);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _assertUpgradeCalls(
        Controller.Action[] memory _actions,
        uint256 _from,
        address[] memory _proxies,
        address _impl,
        bool _withInit2
    )
        private
        pure
    {
        for (uint256 i; i < _proxies.length; ++i) {
            Controller.Action memory action = _actions[_from + i];
            assertEq(action.target, _proxies[i], "target");
            assertEq(action.value, 0, "value");
            bytes memory expected = _withInit2
                ? abi.encodeCall(
                    UUPSUpgradeable.upgradeToAndCall,
                    (_impl, abi.encodeCall(BridgedERC20V2.init2, ()))
                )
                : abi.encodeCall(UUPSUpgradeable.upgradeTo, (_impl));
            assertEq(action.data, expected, "calldata");
        }
    }

    function _assertL2Budget(
        Proposal0030HarnessBase _part,
        uint256 _dataLength,
        uint256 _measured
    )
        private
        pure
    {
        Proposal0030Base.Implementations memory l2 = _impls(0x20);
        IBridge.Message memory m = _part.exposedBuildL2Message(l2);
        assertEq(m.data.length, _dataLength, "message data length moved");
        uint256 budget = m.gasLimit - _messageMinGasLimit(m.data.length);
        assertGe(budget, 2 * _measured, "less than 2x the measured batch");
        assertLe(budget, _RELAYER_INVOCATION_CEILING, "not relayable under EIP-7825");
        assertLt(m.gasLimit, _TX_GAS_CAP, "gas limit above the transaction cap");
    }

    /// @dev `Bridge.getMessageMinGasLimit`, reproduced so this test needs no deployed bridge.
    /// `Proposal0030Fork.t.sol` reads the live bridge's.
    function _messageMinGasLimit(uint256 _dataLength) private pure returns (uint256) {
        return ((_dataLength + 31) / 32 * 32 + 416) * 16 + 800_000;
    }

    function _assertActionFile(
        string memory _part,
        Proposal0030HarnessBase _harness
    )
        private
    {
        string memory path =
            string.concat("script/layer1/proposals/Proposal0030", _part, ".action.md");
        string memory file = vm.readFile(path);
        string[] memory afterLabel = vm.split(file, "- Calldata: `");
        assertEq(afterLabel.length, 2, "action file has no single Calldata line");
        string memory committedHex = vm.split(afterLabel[1], "`")[0];
        Proposal0030Base.Implementations memory l1 = Proposal0030Base.Implementations({
            bridgedErc20: _harness.BRIDGED_ERC20_NEW_IMPL_L1(),
            bridgedErc721: _harness.BRIDGED_ERC721_NEW_IMPL_L1(),
            bridgedErc1155: _harness.BRIDGED_ERC1155_NEW_IMPL_L1()
        });
        Proposal0030Base.Implementations memory l2 = Proposal0030Base.Implementations({
            bridgedErc20: _harness.BRIDGED_ERC20_NEW_IMPL_L2(),
            bridgedErc721: _harness.BRIDGED_ERC721_NEW_IMPL_L2(),
            bridgedErc1155: _harness.BRIDGED_ERC1155_NEW_IMPL_L2()
        });
        assertEq(
            vm.parseBytes(committedHex),
            abi.encode(_harness.exposedBuildAllActions(l1, l2)),
            string.concat(path, " is stale -- regenerate with `P=0030", _part, " pnpm proposal`")
        );
        assertTrue(vm.contains(file, vm.toString(L1.DAO_CONTROLLER)), "wrong target contract");
    }

    function _placeholdersPending() private view returns (bool) {
        return a.BRIDGED_ERC20_NEW_IMPL_L1() == address(0)
            || a.BRIDGED_ERC721_NEW_IMPL_L1() == address(0)
            || a.BRIDGED_ERC1155_NEW_IMPL_L1() == address(0)
            || a.BRIDGED_ERC20_NEW_IMPL_L2() == address(0)
            || a.BRIDGED_ERC721_NEW_IMPL_L2() == address(0)
            || a.BRIDGED_ERC1155_NEW_IMPL_L2() == address(0);
    }

    /// @dev Distinct non-zero stand-ins for one chain's implementations.
    function _impls(uint160 _base) private pure returns (Proposal0030Base.Implementations memory) {
        return Proposal0030Base.Implementations({
            bridgedErc20: address(_base + 1),
            bridgedErc721: address(_base + 2),
            bridgedErc1155: address(_base + 3)
        });
    }

    function _allListed() private pure returns (address[] memory all_) {
        address[][7] memory lists = [
            Tokens.l1Erc20V1(),
            Tokens.l1Erc20V2(),
            Tokens.l1Erc721(),
            Tokens.l2Erc20V1(),
            Tokens.l2Erc20V2(),
            Tokens.l2Erc721(),
            Tokens.l2Erc1155()
        ];
        uint256 n;
        for (uint256 i; i < lists.length; ++i) {
            n += lists[i].length;
        }
        all_ = new address[](n);
        uint256 k;
        for (uint256 i; i < lists.length; ++i) {
            for (uint256 j; j < lists[i].length; ++j) {
                all_[k++] = lists[i][j];
            }
        }
    }
}
