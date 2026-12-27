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
import {
    Proposal0030Forwarders as Forwarders
} from "script/layer1/proposals/Proposal0030Forwarders.sol";
import { Proposal0030Tokens as Tokens } from "script/layer1/proposals/Proposal0030Tokens.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @notice Checks the proxy lists, encoded actions and gas budgets for Proposal0030A, B and C.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030Test is Test {
    // EIP-7825 caps every transaction at 2^24 gas.
    uint256 private constant _TX_GAS_CAP = 16_777_216;

    // The Osaka rehearsal measured about 620 gas per byte in Multisig.execute.
    uint256 private constant _MAX_DAO_ACTION_BYTES = 15_000;

    // Taiko tokens the vault did not deploy, which no part may touch.
    address private constant _L2_NATIVE_USDC = 0x07d83526730c7438048D55A4fc0b850e2aaB6f0b;
    address private constant _L2_BRIDGED_TAIKO = 0xA9d23408b9bA935c230493c40C73824Df71A0975;

    // Cold-state gas of each part's L2 actions, `checkBeacon` guard included, measured by
    // `test_l2_gas_part*` in `Proposal0030Fork.t.sol` at Taiko block 15,595,807 (413,060,
    // 1,642,007 and 1,244,287) and rounded up to the next 50,000.
    uint256 private constant _L2_GAS_A = 450_000;
    uint256 private constant _L2_GAS_B = 1_650_000;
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

    function test_tokenLists_haveTheEnumeratedSizes() external pure {
        assertEq(Tokens.l1Erc20V1().length, 4);
        assertEq(Tokens.l1Erc20V2().length, 9);
        assertEq(Tokens.l1Erc721().length, 9);
        assertEq(Tokens.l2Erc20V1().length, 15);
        assertEq(Tokens.l2Erc20V2().length, 18);
        assertEq(Tokens.l2Erc721().length, 61);
        assertEq(Tokens.l2Erc1155().length, 19);
    }

    function test_tokenLists_areDisjointAndExcludeNonVaultTokens() external pure {
        address[] memory all = _allListed();
        assertEq(all.length, 135);
        for (uint256 i; i < all.length; ++i) {
            assertTrue(all[i] != address(0), "zero address listed");
            assertTrue(all[i] != _L2_NATIVE_USDC, "native USDC listed");
            assertTrue(all[i] != _L2_BRIDGED_TAIKO, "bridged TAIKO listed");
            for (uint256 j = i + 1; j < all.length; ++j) {
                assertTrue(all[i] != all[j], string.concat("listed twice: ", vm.toString(all[i])));
            }
        }
    }

    /// @notice Pin each batch in execution order, including the vault checks before any upgrade.
    function test_parts_checkBeaconsThenUpgradeEachProxyWithTheRightCall() external view {
        assertEq(BridgedTokenForwarder.checkBeacon.selector, bytes4(0x26a2541a));
        Proposal0030Base.Forwarders memory l1 = _standIns(0x10);
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);

        Controller.Action[] memory l1Actions = a.exposedBuildL1Actions(l1);
        _assertForwarderCheck(l1Actions[0], l1.erc20, L1.ERC20_VAULT);
        _assertForwarderCheck(l1Actions[1], l1.erc721, L1.ERC721_VAULT);
        _assertUpgradeCalls(l1Actions, 2, Tokens.l1Erc20V1(), l1.erc20, true);
        _assertUpgradeCalls(l1Actions, 6, Tokens.l1Erc20V2(), l1.erc20, false);
        _assertUpgradeCalls(l1Actions, 15, Tokens.l1Erc721(), l1.erc721, false);
        assertEq(l1Actions.length, 24);

        assertEq(b.exposedBuildL1Actions(l1).length, 0, "part B has L1 actions");
        assertEq(c.exposedBuildL1Actions(l1).length, 0, "part C has L1 actions");

        (,, Controller.Action[] memory l2A) = a.exposedBuildL2Actions(l2);
        _assertForwarderCheck(l2A[0], l2.erc1155, L2.ERC1155_VAULT);
        _assertUpgradeCalls(l2A, 1, Tokens.l2Erc1155(), l2.erc1155, false);
        assertEq(l2A.length, 20);

        (,, Controller.Action[] memory l2B) = b.exposedBuildL2Actions(l2);
        _assertForwarderCheck(l2B[0], l2.erc20, L2.ERC20_VAULT);
        _assertUpgradeCalls(l2B, 1, Tokens.l2Erc20V1(), l2.erc20, true);
        _assertUpgradeCalls(l2B, 16, Tokens.l2Erc20V2(), l2.erc20, false);
        assertEq(l2B.length, 34);

        (,, Controller.Action[] memory l2C) = c.exposedBuildL2Actions(l2);
        _assertForwarderCheck(l2C[0], l2.erc721, L2.ERC721_VAULT);
        _assertUpgradeCalls(l2C, 1, Tokens.l2Erc721(), l2.erc721, false);
        assertEq(l2C.length, 62);
    }

    /// @notice Count upgrades independently of their positions using the recorded addresses.
    function test_parts_upgradeEachListedProxyExactlyOnceAcrossAllBatches() external view {
        Controller.Action[][4] memory batches;
        batches[0] = a.exposedBuildL1Actions();
        (,, batches[1]) = a.exposedBuildL2Actions();
        (,, batches[2]) = b.exposedBuildL2Actions();
        (,, batches[3]) = c.exposedBuildL2Actions();

        address[] memory all = _allListed();
        uint256[] memory upgrades = new uint256[](all.length);
        uint256 total;
        for (uint256 i; i < batches.length; ++i) {
            Controller.Action[] memory actions = batches[i];
            for (uint256 j; j < actions.length; ++j) {
                if (bytes4(actions[j].data) == BridgedTokenForwarder.checkBeacon.selector) {
                    continue;
                }
                uint256 at = _indexOf(all, actions[j].target);
                assertLt(at, all.length, "unlisted upgrade target");
                ++upgrades[at];
                ++total;
            }
        }

        assertEq(total, 135, "upgrades across the parts");
        for (uint256 i; i < all.length; ++i) {
            assertEq(upgrades[i], 1, string.concat(vm.toString(all[i]), ": not upgraded once"));
        }
    }

    /// @notice Each proposal sends one unordered, zero-fee message to the DelegateController.
    function test_parts_wrapTheL2BatchInOneUnorderedMessage() external view {
        Proposal0030Base.Forwarders memory l1 = _standIns(0x10);
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);
        Proposal0030HarnessBase[3] memory parts = _parts();
        uint256[3] memory l1Counts = [uint256(24), 0, 0];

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

    /// @notice No part can be generated while a forwarder of its chain is missing, whether or not
    /// the part uses that forwarder.
    function test_RevertWhen_AForwarderIsMissing() external {
        // One struct per case: array elements built from one memory struct would all alias it,
        // and every case would end up with all three forwarders missing.
        Proposal0030Base.Forwarders[3] memory missing =
            [_standIns(0x10), _standIns(0x10), _standIns(0x10)];
        missing[0].erc20 = address(0);
        missing[1].erc721 = address(0);
        missing[2].erc1155 = address(0);

        // Each case misses exactly one forwarder, a different one each.
        for (uint256 i; i < missing.length; ++i) {
            assertEq(missing[i].erc20 == address(0), i == 0, "ERC20 forwarder of the case");
            assertEq(missing[i].erc721 == address(0), i == 1, "ERC721 forwarder of the case");
            assertEq(missing[i].erc1155 == address(0), i == 2, "ERC1155 forwarder of the case");
        }

        for (uint256 i; i < missing.length; ++i) {
            vm.expectRevert(Proposal0030Base.ForwarderNotRecorded.selector);
            a.exposedBuildL1Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ForwarderNotRecorded.selector);
            a.exposedBuildL2Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ForwarderNotRecorded.selector);
            b.exposedBuildL2Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ForwarderNotRecorded.selector);
            c.exposedBuildL2Actions(missing[i]);
        }
    }

    /// @notice The builders `P=0030x pnpm proposal` runs encode exactly the recorded forwarders:
    /// the same batches the tests above pin, with the recorded addresses in place of the stand-ins.
    function test_productionBuilders_encodeTheRecordedForwarders() external view {
        Proposal0030Base.Forwarders memory l1 = a.exposedL1Forwarders();
        Proposal0030Base.Forwarders memory l2 = a.exposedL2Forwarders();

        assertEq(
            abi.encode(a.exposedBuildL1Actions()),
            abi.encode(a.exposedBuildL1Actions(l1)),
            "part A L1 actions"
        );
        assertEq(b.exposedBuildL1Actions().length, 0, "part B has L1 actions");
        assertEq(c.exposedBuildL1Actions().length, 0, "part C has L1 actions");

        Proposal0030HarnessBase[3] memory parts = _parts();
        for (uint256 p; p < parts.length; ++p) {
            (uint64 id, uint32 gasLimit, Controller.Action[] memory actions) =
                parts[p].exposedBuildL2Actions();
            (uint64 expectedId, uint32 expectedGasLimit, Controller.Action[] memory expected) =
                parts[p].exposedBuildL2Actions(l2);
            assertEq(id, expectedId, "execution id");
            assertEq(gasLimit, expectedGasLimit, "gas limit");
            assertEq(abi.encode(actions), abi.encode(expected), "L2 actions");
        }
    }

    /// @notice Pin the payload sizes used in the Aragon gas estimate.
    function test_daoActionPayloads_stayWellUnderTheTransactionGasCap() external view {
        Proposal0030Base.Forwarders memory l1 = _standIns(0x10);
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);

        Proposal0030HarnessBase[3] memory parts = _parts();
        uint256[3] memory sizes = [uint256(11_172), 9988, 14_820];
        for (uint256 i; i < parts.length; ++i) {
            uint256 size = parts[i].exposedDaoActionData(l1, l2).length;
            assertEq(size, sizes[i], "payload size changed");
            assertLe(size, _MAX_DAO_ACTION_BYTES);
        }
    }

    /// @notice Each message's invocation budget, its gas limit minus the bridge's own minimum,
    /// covers at least twice the measured cost of its batch, and stays forwardable by a relayer
    /// under the cap.
    function test_l2GasLimits_coverTheMeasuredBatchesTwiceAndStayRelayable() external view {
        _assertL2Budget(a, 4644, _L2_GAS_A);
        _assertL2Budget(b, 9220, _L2_GAS_B);
        _assertL2Budget(c, 14_052, _L2_GAS_C);
    }

    function test_actionFiles_MatchTheBuiltCalldata() external {
        _assertActionFile("A", a);
        _assertActionFile("B", b);
        _assertActionFile("C", c);
    }

    /// @dev Nothing else ties the links, which are text, to the recorded forwarders and to the
    /// token implementations that the vaults name since Proposal0029.
    function test_codediffLinks_compareWhatEachForwarderReplaces() external {
        address forwarder;
        address tokenImpl;

        forwarder = Forwarders.BRIDGED_ERC20_FORWARDER_L1;
        tokenImpl = 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9;
        _assertCodediffs(1, 0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3, forwarder, tokenImpl);
        _assertCodediffs(1, 0x65666141a541423606365123Ed280AB16a09A2e1, forwarder, tokenImpl);
        _assertCodediffs(1, 0x9ccB9eBa4335096c5B64f050C3c734632D497c3b, forwarder, tokenImpl);

        forwarder = Forwarders.BRIDGED_ERC721_FORWARDER_L1;
        tokenImpl = 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A;
        _assertCodediffs(1, 0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7, forwarder, tokenImpl);
        _assertCodediffs(1, 0xD9c9dB7519011437C54BCD32495c0347A410bc4D, forwarder, tokenImpl);

        forwarder = Forwarders.BRIDGED_ERC1155_FORWARDER_L1;
        tokenImpl = 0x10050d29cD19a7B18D0A34106965FAf318694ABF;
        _assertCodediffs(1, 0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e, forwarder, tokenImpl);

        forwarder = Forwarders.BRIDGED_ERC20_FORWARDER_L2;
        tokenImpl = 0x9A871574295b07d00afDbC3c4cFe26D230fa7810;
        _assertCodediffs(167_000, 0x0167000000000000000000000000000000010096, forwarder, tokenImpl);
        _assertCodediffs(167_000, 0x98161D67f762A9E589E502348579FA38B1Ac47A8, forwarder, tokenImpl);
        _assertCodediffs(167_000, 0xD6601cdea5857338EbdEE4CF38298aff43f01431, forwarder, tokenImpl);

        forwarder = Forwarders.BRIDGED_ERC721_FORWARDER_L2;
        tokenImpl = 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB;
        _assertCodediffs(167_000, 0x0167000000000000000000000000000000010097, forwarder, tokenImpl);

        forwarder = Forwarders.BRIDGED_ERC1155_FORWARDER_L2;
        tokenImpl = 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9;
        _assertCodediffs(167_000, 0x0167000000000000000000000000000000010098, forwarder, tokenImpl);
        _assertCodediffs(167_000, 0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F, forwarder, tokenImpl);
    }

    /// @dev Requires the forwarder link in the address file, and both links in the runbook.
    function _assertCodediffs(
        uint256 _chainId,
        address _old,
        address _forwarder,
        address _tokenImpl
    )
        private
    {
        string memory dir = "script/layer1/proposals/";
        string memory forwarderUrl = _codediffUrl(_chainId, _old, _forwarder);
        string memory tokenUrl = _codediffUrl(_chainId, _old, _tokenImpl);
        string memory runbook = vm.readFile(string.concat(dir, "Proposal0030.md"));
        assertTrue(
            vm.contains(
                vm.readFile(string.concat(dir, "Proposal0030Forwarders.sol")),
                string.concat(forwarderUrl, "\n")
            ),
            string.concat("Proposal0030Forwarders.sol: ", forwarderUrl)
        );
        assertTrue(
            vm.contains(runbook, string.concat("[forwarder](", forwarderUrl, ")")),
            string.concat("Proposal0030.md: ", forwarderUrl)
        );
        assertTrue(
            vm.contains(runbook, string.concat("[token code](", tokenUrl, ")")),
            string.concat("Proposal0030.md: ", tokenUrl)
        );
    }

    function _codediffUrl(
        uint256 _chainId,
        address _old,
        address _new
    )
        private
        pure
        returns (string memory)
    {
        return string.concat(
            "https://codediff.taiko.xyz/?addr=",
            vm.toString(_old),
            "&newimpl=",
            vm.toString(_new),
            "&chainid=",
            vm.toString(_chainId)
        );
    }

    function _assertForwarderCheck(
        Controller.Action memory _action,
        address _forwarder,
        address _vault
    )
        private
        pure
    {
        assertEq(_action.target, _forwarder, "forwarder check target");
        assertEq(_action.value, 0, "forwarder check value");
        assertEq(
            _action.data,
            abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_vault)),
            "forwarder check calldata"
        );
    }

    function _assertUpgradeCalls(
        Controller.Action[] memory _actions,
        uint256 _from,
        address[] memory _proxies,
        address _forwarder,
        bool _withInit2
    )
        private
        pure
    {
        for (uint256 i; i < _proxies.length; ++i) {
            Controller.Action memory action = _actions[_from + i];
            assertEq(action.target, _proxies[i], "target");
            assertEq(action.value, 0, "value");
            assertEq(action.data, _upgradeCall(_forwarder, _withInit2), "calldata");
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
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);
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
        assertEq(
            vm.parseBytes(committedHex),
            abi.encode(
                _harness.exposedBuildAllActions(
                    _harness.exposedL1Forwarders(), _harness.exposedL2Forwarders()
                )
            ),
            string.concat(path, " is stale -- regenerate with `P=0030", _part, " pnpm proposal`")
        );
        assertTrue(vm.contains(file, vm.toString(L1.DAO_CONTROLLER)), "wrong target contract");
    }

    /// @dev The calldata that points a proxy at `_forwarder`.
    function _upgradeCall(
        address _forwarder,
        bool _withInit2
    )
        private
        pure
        returns (bytes memory)
    {
        return _withInit2
            ? abi.encodeCall(
                UUPSUpgradeable.upgradeToAndCall,
                (_forwarder, abi.encodeCall(BridgedERC20V2.init2, ()))
            )
            : abi.encodeCall(UUPSUpgradeable.upgradeTo, (_forwarder));
    }

    function _parts() private view returns (Proposal0030HarnessBase[3] memory) {
        return [Proposal0030HarnessBase(a), Proposal0030HarnessBase(b), Proposal0030HarnessBase(c)];
    }

    /// @dev The index of `_item` in `_list`, or the list's length.
    function _indexOf(
        address[] memory _list,
        address _item
    )
        private
        pure
        returns (uint256 i_)
    {
        while (i_ < _list.length && _list[i_] != _item) {
            ++i_;
        }
    }

    /// @dev Distinct non-zero stand-ins for one chain's forwarders.
    function _standIns(uint160 _base) private pure returns (Proposal0030Base.Forwarders memory) {
        return Proposal0030Base.Forwarders({
            erc20: address(_base + 1), erc721: address(_base + 2), erc1155: address(_base + 3)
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
