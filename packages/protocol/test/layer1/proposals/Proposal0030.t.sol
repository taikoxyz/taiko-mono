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
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @notice Pins Proposal0030's three parts without an RPC: which proxies each part points at a
/// forwarder, which forwarders each batch checks against their vault first, how every action is
/// encoded, how the L2 batch is wrapped, and the payload sizes and gas limits the gas analysis in
/// Proposal0030.md rests on.
/// `Proposal0030Fork.t.sol` rehearses the same parts against live state.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030Test is Test {
    /// @dev One batch as one controller executes it, with what it may touch on its chain. The
    /// arrays are ordered ERC20, ERC721, ERC1155.
    struct Batch {
        string name;
        Controller.Action[] actions;
        address[3] vaults;
        address[3] forwarders;
        address[][3] proxies;
    }

    // EIP-7825 caps every transaction at 2^24 gas.
    uint256 private constant _TX_GAS_CAP = 16_777_216;

    // The largest payload a part's single Aragon action may carry. `Multisig.execute` stores the
    // payload a second time in one transaction; measured on a mainnet fork at about 620 gas per
    // byte for the largest of these payloads (Proposal0030.md), so 15,000 bytes is about 9,300,000
    // gas, 55% of the cap.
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

    // ---------------------------------------------------------------
    // Token lists
    // ---------------------------------------------------------------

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

    // ---------------------------------------------------------------
    // Coverage and encoding
    // ---------------------------------------------------------------

    /// @notice Every batch is laid out as reviewed: first one `checkBeacon(vault)` call on each
    /// forwarder it installs, then one upgrade per listed proxy, each on its own chain, to the
    /// forwarder of its standard, with `init2()` exactly for the version-1 ERC20 proxies.
    function test_parts_upgradeEveryListedProxyOnceWithTheRightCall() external view {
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

        // The five forwarder checks are not upgrades: the parts still upgrade exactly the 135
        // listed proxies.
        uint256 forwarderChecks = 2 + 1 + 1 + 1;
        assertEq(
            l1Actions.length + l2A.length + l2B.length + l2C.length - forwarderChecks,
            _allListed().length
        );
    }

    /// @notice The guard actions, byte for byte. Each is a call to the forwarder the batch is about
    /// to install, `checkBeacon` with the vault whose tokens move there, so a forwarder recorded
    /// under the wrong standard stops its batch before the first upgrade.
    function test_parts_guardEachBatchWithCheckBeaconOnTheForwardersTheyInstall() external view {
        Proposal0030Base.Forwarders memory l1 = _standIns(0x10);
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);
        assertEq(BridgedTokenForwarder.checkBeacon.selector, bytes4(0x26a2541a));

        Controller.Action[] memory l1Actions = a.exposedBuildL1Actions(l1);
        assertEq(l1Actions[0].target, l1.erc20, "part A L1 action 0 target");
        assertEq(l1Actions[0].value, 0, "part A L1 action 0 value");
        assertEq(
            l1Actions[0].data,
            abi.encodeWithSelector(bytes4(0x26a2541a), L1.ERC20_VAULT),
            "part A L1 action 0 calldata"
        );
        assertEq(l1Actions[1].target, l1.erc721, "part A L1 action 1 target");
        assertEq(l1Actions[1].value, 0, "part A L1 action 1 value");
        assertEq(
            l1Actions[1].data,
            abi.encodeWithSelector(bytes4(0x26a2541a), L1.ERC721_VAULT),
            "part A L1 action 1 calldata"
        );

        (,, Controller.Action[] memory l2A) = a.exposedBuildL2Actions(l2);
        assertEq(l2A[0].target, l2.erc1155, "part A L2 action 0 target");
        assertEq(l2A[0].value, 0, "part A L2 action 0 value");
        assertEq(
            l2A[0].data,
            abi.encodeWithSelector(bytes4(0x26a2541a), L2.ERC1155_VAULT),
            "part A L2 action 0 calldata"
        );

        (,, Controller.Action[] memory l2B) = b.exposedBuildL2Actions(l2);
        assertEq(l2B[0].target, l2.erc20, "part B L2 action 0 target");
        assertEq(l2B[0].value, 0, "part B L2 action 0 value");
        assertEq(
            l2B[0].data,
            abi.encodeWithSelector(bytes4(0x26a2541a), L2.ERC20_VAULT),
            "part B L2 action 0 calldata"
        );

        (,, Controller.Action[] memory l2C) = c.exposedBuildL2Actions(l2);
        assertEq(l2C[0].target, l2.erc721, "part C L2 action 0 target");
        assertEq(l2C[0].value, 0, "part C L2 action 0 value");
        assertEq(
            l2C[0].data,
            abi.encodeWithSelector(bytes4(0x26a2541a), L2.ERC721_VAULT),
            "part C L2 action 0 calldata"
        );

        // No batch carries a second guard further down.
        Batch[4] memory batches = _batches();
        uint256[4] memory guards = [uint256(2), 1, 1, 1];
        for (uint256 i; i < batches.length; ++i) {
            uint256 found;
            for (uint256 j; j < batches[i].actions.length; ++j) {
                if (_isForwarderCheck(batches[i].actions[j])) {
                    assertLt(
                        j, guards[i], string.concat(batches[i].name, ": guard after an upgrade")
                    );
                    ++found;
                }
            }
            assertEq(found, guards[i], string.concat(batches[i].name, ": guard count"));
        }
    }

    /// @notice Counted independently of where an action sits in its batch: across the four
    /// batches every listed proxy is the target of exactly one upgrade, and no action is anything
    /// but a forwarder check or an upgrade of a listed proxy.
    function test_parts_upgradeEachListedProxyExactlyOnceAcrossAllBatches() external view {
        address[] memory all = _allListed();
        uint256[] memory upgrades = new uint256[](all.length);
        Batch[4] memory batches = _batches();

        uint256 total;
        for (uint256 i; i < batches.length; ++i) {
            Controller.Action[] memory actions = batches[i].actions;
            for (uint256 j; j < actions.length; ++j) {
                if (_isForwarderCheck(actions[j])) continue;
                uint256 at = _indexOf(all, actions[j].target);
                assertLt(at, all.length, string.concat(batches[i].name, ": unlisted target"));
                ++upgrades[at];
                ++total;
            }
        }

        assertEq(total, 135, "upgrades across the parts");
        for (uint256 i; i < all.length; ++i) {
            assertEq(upgrades[i], 1, string.concat(vm.toString(all[i]), ": not upgraded once"));
        }
    }

    /// @notice A proxy pointed at a forwarder whose vault is not a beacon yet reverts on every
    /// call, and one pointed at another standard's forwarder runs the wrong token logic. So every
    /// batch checks, before its first upgrade, the forwarder of each standard it moves against
    /// that standard's vault, sends each proxy to the forwarder checked for its standard, and
    /// checks no forwarder it does not install: a check on an unrelated one would only add a way
    /// for the batch to fail.
    function test_parts_checkEveryForwarderTheyInstallBeforeTheFirstUpgrade() external view {
        Batch[4] memory batches = _batches();
        for (uint256 i; i < batches.length; ++i) {
            _assertForwarderChecks(batches[i]);
        }

        // Pinned on top of the rule above: which standards each batch checks today.
        _assertChecked(batches[0], [true, true, false]);
        _assertChecked(batches[1], [false, false, true]);
        _assertChecked(batches[2], [true, false, false]);
        _assertChecked(batches[3], [false, true, false]);
    }

    /// @notice Each part is what `BuildProposal` submits: its L1 actions, then one `sendMessage`
    /// from the DAO controller to the DelegateController, unordered (execution id 0), carrying no
    /// value or fee, relayable by anyone and processable by the permissionless executor.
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

    // ---------------------------------------------------------------
    // Placeholders
    // ---------------------------------------------------------------

    /// @notice No part can be generated while a forwarder of its chain is a placeholder, whether
    /// or not the part uses that forwarder.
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
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            a.exposedBuildL1Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            a.exposedBuildL2Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            b.exposedBuildL2Actions(missing[i]);
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            c.exposedBuildL2Actions(missing[i]);
        }
    }

    /// @notice The builders `P=0030x pnpm proposal` runs read the forwarder constants. While a
    /// chain's constants are placeholders they revert, so no action file can be generated with a
    /// zero forwarder in it. Skipped once both chains' forwarders are recorded;
    /// `test_productionBuilders_encodeTheRecordedForwarders` takes over then.
    function test_productionBuilders_RevertWhen_ForwardersArePlaceholders() external {
        bool l1Pending = _anyPlaceholder(a.exposedL1Forwarders());
        bool l2Pending = _anyPlaceholder(a.exposedL2Forwarders());
        if (!l1Pending && !l2Pending) {
            vm.skip(true, "Proposal0030 forwarders are recorded for both chains");
            return;
        }

        if (l1Pending) {
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            a.exposedBuildL1Actions();
        }
        if (l2Pending) {
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            a.exposedBuildL2Actions();
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            b.exposedBuildL2Actions();
            vm.expectRevert(Proposal0030Base.ForwarderNotDeployed.selector);
            c.exposedBuildL2Actions();
        }

        // Parts B and C have no L1 actions, so nothing of theirs waits for an Ethereum forwarder.
        assertEq(b.exposedBuildL1Actions().length, 0, "part B has L1 actions");
        assertEq(c.exposedBuildL1Actions().length, 0, "part C has L1 actions");
    }

    /// @notice Once a chain's forwarders are recorded, the production builders encode exactly
    /// those: the same batches the tests above pin, with the constants in place of the stand-ins.
    /// Skipped while both chains' constants are placeholders.
    function test_productionBuilders_encodeTheRecordedForwarders() external {
        Proposal0030Base.Forwarders memory l1 = a.exposedL1Forwarders();
        Proposal0030Base.Forwarders memory l2 = a.exposedL2Forwarders();
        bool l1Pending = _anyPlaceholder(l1);
        bool l2Pending = _anyPlaceholder(l2);
        if (l1Pending && l2Pending) {
            vm.skip(true, "Proposal0030 forwarders are not deployed yet");
            return;
        }

        if (!l1Pending) {
            _assertDistinct(l1);
            assertEq(
                abi.encode(a.exposedBuildL1Actions()),
                abi.encode(a.exposedBuildL1Actions(l1)),
                "part A L1 actions"
            );
        }
        if (!l2Pending) {
            _assertDistinct(l2);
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
    }

    // ---------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------

    /// @notice The payload each part's Aragon proposal stores. Sizes do not depend on the
    /// forwarder addresses. A change that grows a part past the limit needs the Aragon flow
    /// re-measured (Proposal0030.md) before it is trusted.
    function test_daoActionPayloads_stayWellUnderTheTransactionGasCap() external view {
        Proposal0030Base.Forwarders memory l1 = _standIns(0x10);
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);

        assertEq(a.exposedDaoActionData(l1, l2).length, 11_172, "part A payload moved");
        assertEq(b.exposedDaoActionData(l1, l2).length, 9988, "part B payload moved");
        assertEq(c.exposedDaoActionData(l1, l2).length, 14_820, "part C payload moved");

        assertLe(a.exposedDaoActionData(l1, l2).length, _MAX_DAO_ACTION_BYTES);
        assertLe(b.exposedDaoActionData(l1, l2).length, _MAX_DAO_ACTION_BYTES);
        assertLe(c.exposedDaoActionData(l1, l2).length, _MAX_DAO_ACTION_BYTES);
    }

    /// @notice Each message's invocation budget, its gas limit minus the bridge's own minimum,
    /// covers at least twice the measured cost of its batch, and stays forwardable by a relayer
    /// under the cap.
    function test_l2GasLimits_coverTheMeasuredBatchesTwiceAndStayRelayable() external view {
        _assertL2Budget(a, 4644, _L2_GAS_A);
        _assertL2Budget(b, 9220, _L2_GAS_B);
        _assertL2Budget(c, 14_052, _L2_GAS_C);
    }

    // ---------------------------------------------------------------
    // Action files
    // ---------------------------------------------------------------

    /// @dev Each `Proposal0030x.action.md` is the payload the DAO executes, generated out of band
    /// by `P=0030x pnpm proposal`. This compares the committed calldata against what the part
    /// builds now. Skipped while the forwarders are placeholders: no action file can exist
    /// before them, and `test_productionBuilders_RevertWhen_ForwardersArePlaceholders` pins that
    /// phase.
    function test_actionFiles_MatchTheBuiltCalldata() external {
        if (_placeholdersPending()) {
            vm.skip(true, "Proposal0030 forwarders are not deployed yet");
            return;
        }
        _assertActionFile("A", a);
        _assertActionFile("B", b);
        _assertActionFile("C", c);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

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

    /// @dev Whether an action calls `checkBeacon`, whatever its target and argument.
    function _isForwarderCheck(Controller.Action memory _action) private pure returns (bool) {
        return _action.data.length >= 4
            && bytes4(_action.data) == BridgedTokenForwarder.checkBeacon.selector;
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

    /// @dev Walks one batch in execution order. An action is either the check of one standard's
    /// forwarder against that standard's vault, or the upgrade of a proxy listed for the batch's
    /// chain to the forwarder checked for its standard; nothing else may appear.
    function _assertForwarderChecks(Batch memory _batch) private pure {
        bool[3] memory checked;
        bool[3] memory moved;

        for (uint256 i; i < _batch.actions.length; ++i) {
            Controller.Action memory action = _batch.actions[i];
            string memory at = string.concat(_batch.name, " action ", vm.toString(i));
            assertEq(action.value, 0, string.concat(at, ": value"));

            if (_isForwarderCheck(action)) {
                uint256 checkedStandard = _standardOfForwarder(_batch, action.target);
                assertLt(checkedStandard, 3, string.concat(at, ": checks no forwarder"));
                assertEq(
                    action.data,
                    abi.encodeCall(
                        BridgedTokenForwarder.checkBeacon, (_batch.vaults[checkedStandard])
                    ),
                    string.concat(at, ": forwarder checked against another standard's vault")
                );
                assertFalse(
                    checked[checkedStandard], string.concat(at, ": forwarder checked twice")
                );
                assertFalse(
                    moved[0] || moved[1] || moved[2],
                    string.concat(at, ": forwarder check after an upgrade")
                );
                checked[checkedStandard] = true;
                continue;
            }

            uint256 standard = _standardOfProxy(_batch, action.target);
            assertLt(standard, 3, string.concat(at, ": not a proxy listed for this chain"));
            assertTrue(
                checked[standard], string.concat(at, ": moved before its forwarder is checked")
            );
            bytes32 data = keccak256(action.data);
            address forwarder = _batch.forwarders[standard];
            assertTrue(
                data == keccak256(_upgradeCall(forwarder, false))
                    || data == keccak256(_upgradeCall(forwarder, true)),
                string.concat(at, ": not an upgrade to the forwarder checked for its standard")
            );
            moved[standard] = true;
        }

        for (uint256 s; s < 3; ++s) {
            assertEq(
                checked[s],
                moved[s],
                string.concat(_batch.name, ": checks a forwarder it does not install")
            );
        }
    }

    /// @dev Asserts which of the batch's ERC20, ERC721 and ERC1155 forwarders it checks against
    /// their vault.
    function _assertChecked(Batch memory _batch, bool[3] memory _expected) private pure {
        for (uint256 s; s < 3; ++s) {
            bytes32 check =
                keccak256(abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_batch.vaults[s])));
            bool checked;
            for (uint256 i; i < _batch.actions.length; ++i) {
                Controller.Action memory action = _batch.actions[i];
                if (action.target == _batch.forwarders[s] && keccak256(action.data) == check) {
                    checked = true;
                }
            }
            assertEq(checked, _expected[s], string.concat(_batch.name, ": check set moved"));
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

    /// @dev True while any of the six forwarder constants is still a placeholder.
    function _placeholdersPending() private view returns (bool) {
        return _anyPlaceholder(a.exposedL1Forwarders()) || _anyPlaceholder(a.exposedL2Forwarders());
    }

    function _anyPlaceholder(Proposal0030Base.Forwarders memory _forwarders)
        private
        pure
        returns (bool)
    {
        return _forwarders.erc20 == address(0) || _forwarders.erc721 == address(0)
            || _forwarders.erc1155 == address(0);
    }

    /// @dev One chain's forwarders are three contracts: a repeated address is a forwarder recorded
    /// under the wrong standard. `Proposal0030Fork.t.sol` checks each one's `beacon()`.
    function _assertDistinct(Proposal0030Base.Forwarders memory _forwarders) private pure {
        assertTrue(_forwarders.erc20 != _forwarders.erc721, "ERC20 and ERC721 forwarder equal");
        assertTrue(_forwarders.erc20 != _forwarders.erc1155, "ERC20 and ERC1155 forwarder equal");
        assertTrue(_forwarders.erc721 != _forwarders.erc1155, "ERC721 and ERC1155 forwarder equal");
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

    /// @dev The four batches, built against stand-in forwarders: part A on Ethereum, then parts A,
    /// B and C on Taiko. Parts B and C have no L1 actions.
    function _batches() private view returns (Batch[4] memory batches_) {
        Proposal0030Base.Forwarders memory l1 = _standIns(0x10);
        Proposal0030Base.Forwarders memory l2 = _standIns(0x20);

        batches_[0].name = "part A on Ethereum";
        batches_[0].actions = a.exposedBuildL1Actions(l1);
        batches_[0].vaults = [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT];
        batches_[0].forwarders = [l1.erc20, l1.erc721, l1.erc1155];
        batches_[0].proxies[0] = _concat(Tokens.l1Erc20V1(), Tokens.l1Erc20V2());
        batches_[0].proxies[1] = Tokens.l1Erc721();
        batches_[0].proxies[2] = new address[](0);

        Proposal0030HarnessBase[3] memory parts = _parts();
        string[3] memory names = ["part A on Taiko", "part B on Taiko", "part C on Taiko"];
        for (uint256 p; p < parts.length; ++p) {
            Batch memory batch = batches_[p + 1];
            batch.name = names[p];
            (,, batch.actions) = parts[p].exposedBuildL2Actions(l2);
            batch.vaults = [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT];
            batch.forwarders = [l2.erc20, l2.erc721, l2.erc1155];
            batch.proxies[0] = _concat(Tokens.l2Erc20V1(), Tokens.l2Erc20V2());
            batch.proxies[1] = Tokens.l2Erc721();
            batch.proxies[2] = Tokens.l2Erc1155();
        }
    }

    function _parts() private view returns (Proposal0030HarnessBase[3] memory) {
        return [Proposal0030HarnessBase(a), Proposal0030HarnessBase(b), Proposal0030HarnessBase(c)];
    }

    /// @dev The standard (0 ERC20, 1 ERC721, 2 ERC1155) whose forwarder on the batch's chain is
    /// `_forwarder`, or 3.
    function _standardOfForwarder(
        Batch memory _batch,
        address _forwarder
    )
        private
        pure
        returns (uint256)
    {
        for (uint256 s; s < 3; ++s) {
            if (_batch.forwarders[s] == _forwarder) return s;
        }
        return 3;
    }

    /// @dev The standard under which `_proxy` is listed for the batch's chain, or 3.
    function _standardOfProxy(
        Batch memory _batch,
        address _proxy
    )
        private
        pure
        returns (uint256)
    {
        for (uint256 s; s < 3; ++s) {
            if (_indexOf(_batch.proxies[s], _proxy) < _batch.proxies[s].length) return s;
        }
        return 3;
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

    function _concat(
        address[] memory _a,
        address[] memory _b
    )
        private
        pure
        returns (address[] memory c_)
    {
        c_ = new address[](_a.length + _b.length);
        for (uint256 i; i < _a.length; ++i) {
            c_[i] = _a[i];
        }
        for (uint256 i; i < _b.length; ++i) {
            c_[_a.length + i] = _b[i];
        }
    }
}
