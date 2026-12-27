// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Proposal0030ForkBase,
    Proposal0030GasMeter,
    Proposal0030LookAlikeForwarder
} from "./Proposal0030ForkBase.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { console2 } from "forge-std/src/console2.sol";
import {
    DeployProposal0030ForwardersL1
} from "script/layer1/mainnet/DeployProposal0030ForwardersL1.s.sol";
import { Proposal0030Tokens as Tokens } from "script/layer1/proposals/Proposal0030Tokens.sol";
import {
    DeployProposal0030ForwardersL2
} from "script/layer2/mainnet/DeployProposal0030ForwardersL2.s.sol";
import { DeployProposal0030Forwarders } from "script/shared/DeployProposal0030Forwarders.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibBytes } from "src/shared/libs/LibBytes.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @notice Rehearses Proposal0030's three parts against live Ethereum and Taiko state, through the
/// contracts that will execute them: the DAO controller on Ethereum, and the bridge and the
/// DelegateController on Taiko. `Proposal0030.t.sol` pins the encoding without an RPC.
/// @dev Skipped unless `L1_FORK_URL` (Ethereum tests) or `L2_FORK_URL` (Taiko tests) is set. The
/// tests fork the latest block, or the block `L1_FORK_BLOCK` or `L2_FORK_BLOCK` names: a named
/// block lets forge's RPC cache serve repeated runs, which a rate-limited public endpoint needs.
/// Proposal0030 requires Proposal0029: where that has not executed on the forked chain, a test
/// executes Proposal0029's own batch first and logs that it did.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030ForkTest is Proposal0030ForkBase {
    /// @dev One standard on one chain after its batch: every legacy proxy of the standard behind
    /// the forwarder, with two of them picked out.
    struct Scene {
        Network c;
        address[3] forwarders;
        Kind kind;
        address vault;
        address forwarder;
        Proxy[] legacy;
        // The first and the last listed proxy of the standard.
        address token;
        address sibling;
    }

    // What the marked implementations answer: the one a vault upgrade introduces, and the one a
    // single token is moved to.
    uint256 private constant _MARKER_NEXT = 0x0030;
    uint256 private constant _MARKER_OWN = 0x0031;

    // ---------------------------------------------------------------
    // Forwarder deployment
    // ---------------------------------------------------------------

    /// @notice The deploy script yields one forwarder per Ethereum vault, before Proposal0029 as
    /// well as after it, and each one's guard passes exactly for its own vault once the vaults
    /// are beacons.
    function test_l1_deployScript_deploysOneForwarderPerVault() external {
        if (!_selectL1()) return;
        _rehearseDeployScript(_l1());
    }

    /// @notice The Taiko counterpart of `test_l1_deployScript_deploysOneForwarderPerVault`.
    function test_l2_deployScript_deploysOneForwarderPerVault() external {
        if (!_selectL2()) return;
        _rehearseDeployScript(_l2());
    }

    /// @notice The code comparison every fork test applies to the forwarders it installs accepts
    /// this repository's forwarder built for the vault in question. Needs no RPC.
    function test_forwarderCodeCheck_acceptsTheForwarderOfThisRepository() external {
        address vault = address(new Proposal0030GasMeter());
        address forwarder = address(new BridgedTokenForwarder(vault));

        assertTrue(_isRepositoryForwarder(forwarder, vault), "genuine forwarder rejected");
        _assertForwarderCode(forwarder, vault, "genuine forwarder");
        assertEq(forwarder.code.length, 3031, "forwarder runtime code size moved");
    }

    /// @notice A look-alike that answers `beacon()`, `proxiableUUID()` and `checkBeacon()` like the
    /// real forwarder, and carries one more function writing the owner slot, fails the code
    /// comparison. Needs no RPC.
    function test_forwarderCodeCheck_rejectsAForwarderWithAnExtraFunction() external {
        address vault = address(new Proposal0030GasMeter());
        address lookAlike = address(new Proposal0030LookAlikeForwarder(vault));

        // Every behavioural check passes.
        assertEq(BridgedTokenForwarder(payable(lookAlike)).beacon(), vault, "beacon");
        assertEq(BridgedTokenForwarder(payable(lookAlike)).proxiableUUID(), _IMPL_SLOT, "UUID");
        vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
        BridgedTokenForwarder(payable(lookAlike)).checkBeacon(address(this));
        vm.expectRevert(BridgedTokenForwarder.BTF_NOT_DELEGATED.selector);
        EssentialContract(lookAlike).owner();

        bytes32 codeHash = keccak256(lookAlike.code);
        assertFalse(_isRepositoryForwarder(lookAlike, vault), "look-alike accepted");
        assertEq(keccak256(lookAlike.code), codeHash, "the comparison replaced the code it read");
    }

    /// @notice A genuine forwarder built for another vault fails the code comparison: its beacon
    /// immutable differs. Needs no RPC.
    function test_forwarderCodeCheck_rejectsAForwarderOfAnotherVault() external {
        address vault = address(new Proposal0030GasMeter());
        address otherVault = address(new Proposal0030GasMeter());
        address forwarder = address(new BridgedTokenForwarder(otherVault));

        assertTrue(_isRepositoryForwarder(forwarder, otherVault), "genuine forwarder rejected");
        assertFalse(_isRepositoryForwarder(forwarder, vault), "another vault's forwarder accepted");
    }

    /// @notice A forwarder's vault is an immutable, so each script refuses the other chain.
    function test_l1_deployScript_RevertWhen_RunOnTaiko() external {
        if (!_selectL2()) return;
        DeployProposal0030ForwardersL1 script = new DeployProposal0030ForwardersL1();
        vm.expectRevert(DeployProposal0030Forwarders.WrongChain.selector);
        script.run();
    }

    /// @notice The counterpart of `test_l1_deployScript_RevertWhen_RunOnTaiko`.
    function test_l2_deployScript_RevertWhen_RunOnEthereum() external {
        if (!_selectL1()) return;
        DeployProposal0030ForwardersL2 script = new DeployProposal0030ForwardersL2();
        vm.expectRevert(DeployProposal0030Forwarders.WrongChain.selector);
        script.run();
    }

    // ---------------------------------------------------------------
    // The parts
    // ---------------------------------------------------------------

    /// @notice Part A on Ethereum, executed by the DAO through the DAO controller, points the 13
    /// BridgedERC20 and 9 BridgedERC721 proxies at their forwarders, sends the Taiko batch, and
    /// writes nothing else.
    function test_l1_partA_pointsEveryProxyAtItsForwarderAndWritesNothingElse() external {
        if (!_selectL1()) return;
        Network memory c = _l1();
        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);

        Proxy[] memory proxies = _l1Proxies();
        assertEq(proxies.length, 22, "Ethereum proxies");
        _assertInitVersion(proxies);
        TokenState[] memory stateBefore = _snapshot(proxies);

        Controller.Action[] memory actions = _l1PartAActions(forwarders);
        assertEq(actions.length, 25, "part A actions on Ethereum");
        uint64 messageId = Bridge(payable(L1.BRIDGE)).nextMessageId();

        _expectUpgradeEvents(proxies, forwarders);
        Vm.AccountAccess[] memory accesses = _executeAsDao(actions);

        // Besides the proxies, only the bridge and its signal service change, by one slot each:
        // the bridge's message counter and the signal of the message that carries the Taiko batch.
        SlotChange[] memory carried = _assertOnlyForwardingWrites(
            accesses, c, proxies, stateBefore, forwarders, _addresses(L1.BRIDGE, L1.SIGNAL_SERVICE)
        );
        assertEq(carried.length, 2, "slots changed outside the proxies");
        assertEq(carried[0].account, L1.BRIDGE, "first: not the bridge");
        assertEq(carried[1].account, L1.SIGNAL_SERVICE, "second: not the signal service");
        assertEq(carried[1].valueBefore, bytes32(0), "signal already sent");
        assertEq(Bridge(payable(L1.BRIDGE)).nextMessageId(), messageId + 1, "one message sent");
        _assertForwarded(c, proxies, stateBefore, forwarders);

        console2.log("Ethereum block", block.number);
        console2.log("part A: proxies moved on Ethereum", proxies.length);
    }

    /// @notice Part A on Taiko, relayed through the bridge to the DelegateController, points the
    /// 19 BridgedERC1155 proxies at their forwarder and writes nothing else.
    function test_l2_partA_pointsEveryProxyAtItsForwarderAndWritesNothingElse() external {
        _rehearseL2Part(0, 19);
    }

    /// @notice Part B on Taiko points the 33 BridgedERC20 proxies at their forwarder, brings the 15
    /// version-1 ones to initializer version 2, and writes nothing else.
    function test_l2_partB_pointsEveryProxyAtItsForwarderAndWritesNothingElse() external {
        _rehearseL2Part(1, 33);
    }

    /// @notice Part C on Taiko points the 61 BridgedERC721 proxies at their forwarder and writes
    /// nothing else.
    function test_l2_partC_pointsEveryProxyAtItsForwarderAndWritesNothingElse() external {
        _rehearseL2Part(2, 61);
    }

    // ---------------------------------------------------------------
    // Holdings from before the batch
    // ---------------------------------------------------------------

    /// @notice Tokens held and approvals given on the 22 Ethereum tokens while they run their old
    /// implementations are still there after part A, and those approved can move the tokens.
    function test_l1_partA_keepsEarlierBalancesAndApprovalsUsable() external {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(true);
        if (!forked) return;
        Proxy[] memory proxies = _l1Proxies();
        _seedHoldings(c, proxies);
        _executeAsDao(_l1PartAActions(forwarders));
        _assertAtForwarders(proxies, forwarders);
        _assertHoldingsUsable(proxies);
    }

    /// @notice The same for the 19 ERC1155 tokens part A moves on Taiko.
    function test_l2_partA_keepsEarlierBalancesAndApprovalsUsable() external {
        _rehearseHoldings(0);
    }

    /// @notice The same for the 33 ERC20 tokens part B moves on Taiko.
    function test_l2_partB_keepsEarlierBalancesAndApprovalsUsable() external {
        _rehearseHoldings(1);
    }

    /// @notice The same for the 61 ERC721 tokens part C moves on Taiko.
    function test_l2_partC_keepsEarlierBalancesAndApprovalsUsable() external {
        _rehearseHoldings(2);
    }

    // ---------------------------------------------------------------
    // The guard: Proposal0029 first
    // ---------------------------------------------------------------

    /// @notice Executed before Proposal0029, part A's Ethereum batch reverts as a whole at its
    /// first action, the `checkBeacon` of the ERC20 forwarder, and moves no proxy. Skipped once
    /// Proposal0029 has executed on Ethereum: the state it guards against is gone then.
    function test_l1_partA_RevertWhen_TheVaultsAreNotBeaconsYet() external {
        if (!_selectL1()) return;
        Network memory c = _l1();
        if (_proposal0029Executed(c)) {
            vm.skip(true, "Proposal0029 has executed on Ethereum");
            return;
        }
        address[3] memory forwarders = _forwarders(c);
        Proxy[] memory proxies = _l1Proxies();
        address[] memory implsBefore = _implementations(proxies);

        (bool ok, bytes memory ret, Vm.AccountAccess[] memory accesses) =
            _tryExecuteAsDao(_l1PartAActions(forwarders));

        assertFalse(ok, "part A executed before Proposal0029");
        // The vault does not know `implementation()` and reverts without data, which the
        // controller wraps.
        assertEq(ret, abi.encodeWithSelector(LibBytes.INNER_ERROR.selector, bytes("")), "revert");
        _assertStoppedAtGuard(accesses, forwarders[0], L1.ERC20_VAULT, proxies);
        _assertImplementations(proxies, implsBefore, "moved by a reverted batch");
    }

    /// @notice Relayed before Proposal0029, each part's Taiko message fails at its first action
    /// and stays RETRIABLE, with no proxy moved; retrying it keeps failing. Once Proposal0029 has
    /// executed, anyone can retry that same message, and it moves the part's proxies. Skipped
    /// once Proposal0029 has executed on Taiko.
    function test_l2_parts_stayRetriableUntilTheVaultsAreBeacons() external {
        if (!_selectL2()) return;
        Network memory c = _l2();
        if (_proposal0029Executed(c)) {
            vm.skip(true, "Proposal0029 has executed on Taiko");
            return;
        }
        address[3] memory forwarders = _forwarders(c);
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        IBridge.Message[3] memory messages;
        bytes32[3] memory hashes;

        for (uint256 part; part < 3; ++part) {
            Proxy[] memory proxies = _l2Proxies(part);
            address[] memory implsBefore = _implementations(proxies);
            uint256 kind = uint256(proxies[0].kind);
            messages[part] = _l2Message(part, forwarders);

            Delivery memory delivery = _relay(messages[part], true);
            hashes[part] = delivery.msgHash;

            string memory id = string.concat("part ", _partName(part));
            assertEq(
                uint8(delivery.status),
                uint8(IBridge.Status.RETRIABLE),
                string.concat(id, ": not RETRIABLE")
            );
            assertEq(
                uint8(delivery.reason),
                uint8(IBridge.StatusReason.INVOCATION_FAILED),
                string.concat(id, ": reason")
            );
            _assertStoppedAtGuard(delivery.accesses, forwarders[kind], c.vaults[kind], proxies);
            _assertImplementations(proxies, implsBefore, "moved by a failed batch");

            vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
            vm.prank(_STRANGER);
            bridge.retryMessage(messages[part], false);
            _assertImplementations(proxies, implsBefore, "moved by a failed retry");
        }

        _executeProposal0029(c);
        _assertVaultsAreBeacons(c, true);

        for (uint256 part; part < 3; ++part) {
            Proxy[] memory proxies = _l2Proxies(part);
            _expectUpgradeEvents(proxies, forwarders);
            vm.prank(_STRANGER);
            bridge.retryMessage(messages[part], false);
            assertEq(
                uint8(bridge.messageStatus(hashes[part])),
                uint8(IBridge.Status.DONE),
                string.concat("part ", _partName(part), ": retry did not finish the message")
            );
            _assertAtForwarders(proxies, forwarders);
        }
    }

    // ---------------------------------------------------------------
    // The guard: every forwarder against its vault
    // ---------------------------------------------------------------

    /// @notice With two forwarder addresses swapped in the configuration, part A's Ethereum batch
    /// reverts with `BTF_BEACON_MISMATCH` at the first forwarder that follows another vault, and
    /// moves none of the 22 proxies.
    function test_l1_partA_RevertWhen_TwoForwardersAreSwapped() external {
        if (!_selectL1()) return;
        Network memory c = _l1();
        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);
        Proxy[] memory proxies = _l1Proxies();
        address[] memory implsBefore = _implementations(proxies);

        // Part A moves ERC20 and ERC721 proxies on Ethereum. Whichever two forwarders trade
        // places, one of its two guards meets a forwarder of another vault.
        for (uint256 swap; swap < 3; ++swap) {
            address[3] memory swapped = _transposed(forwarders, swap);
            // The first standard the batch checks whose forwarder is not its own.
            uint256 failing = swapped[0] != forwarders[0] ? 0 : 1;

            (bool ok, bytes memory ret, Vm.AccountAccess[] memory accesses) =
                _tryExecuteAsDao(_l1PartAActions(swapped));

            assertFalse(ok, "part A executed with swapped forwarders");
            assertEq(ret, _wrapped(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector), "revert");
            _assertStoppedAtGuard(accesses, swapped[failing], c.vaults[failing], proxies);
            _assertImplementations(proxies, implsBefore, "moved with swapped forwarders");
        }

        // Configured correctly, the same batch passes.
        _executeAsDao(_l1PartAActions(forwarders));
        _assertAtForwarders(proxies, forwarders);
    }

    /// @notice The regression the guard exists for: with the ERC721 and ERC1155 forwarder
    /// addresses swapped, part C would put all 61 ERC721 proxies on ERC1155 logic and part A all
    /// 19 ERC1155 proxies on ERC721 logic. Both batches revert with `BTF_BEACON_MISMATCH`, relayed
    /// through the bridge both messages stay RETRIABLE, and every one of the 80 proxies keeps the
    /// implementation it had.
    function test_l2_partsAAndC_RevertWhen_TheErc721AndErc1155ForwardersAreSwapped() external {
        if (!_selectL2()) return;
        Network memory c = _l2();
        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);
        address[3] memory swapped = _transposed(forwarders, 2);
        assertEq(swapped[1], forwarders[2], "ERC721 slot holds the ERC1155 forwarder");
        assertEq(swapped[2], forwarders[1], "ERC1155 slot holds the ERC721 forwarder");

        Proxy[] memory erc1155 = _l2Proxies(0);
        Proxy[] memory erc721 = _l2Proxies(2);
        assertEq(erc1155.length, 19, "ERC1155 proxies");
        assertEq(erc721.length, 61, "ERC721 proxies");
        address[] memory erc1155Before = _implementations(erc1155);
        address[] memory erc721Before = _implementations(erc721);

        _assertL2PartStoppedByMismatch(c, 0, swapped);
        _assertL2PartStoppedByMismatch(c, 2, swapped);

        _assertImplementations(erc1155, erc1155Before, "ERC1155 proxy moved");
        _assertImplementations(erc721, erc721Before, "ERC721 proxy moved");

        // Part B moves only ERC20 proxies and is unaffected by this swap.
        _relayPart(1, swapped, false);
        _assertAtForwarders(_l2Proxies(1), forwarders);
        _assertImplementations(erc1155, erc1155Before, "ERC1155 proxy moved by part B");
        _assertImplementations(erc721, erc721Before, "ERC721 proxy moved by part B");
    }

    /// @notice Every other transposition is stopped the same way: whichever two Taiko forwarders
    /// trade places, each part that installs one of them reverts with `BTF_BEACON_MISMATCH` and
    /// moves none of its proxies.
    function test_l2_parts_RevertWhen_TwoForwardersAreSwapped() external {
        if (!_selectL2()) return;
        Network memory c = _l2();
        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);

        for (uint256 swap; swap < 3; ++swap) {
            address[3] memory swapped = _transposed(forwarders, swap);
            for (uint256 part; part < 3; ++part) {
                Proxy[] memory proxies = _l2Proxies(part);
                uint256 kind = uint256(proxies[0].kind);
                if (swapped[kind] == forwarders[kind]) continue;

                address[] memory implsBefore = _implementations(proxies);
                _assertL2PartStoppedByMismatch(c, part, swapped);
                _assertImplementations(proxies, implsBefore, "moved with swapped forwarders");
            }
        }
    }

    // ---------------------------------------------------------------
    // The forwarders are deployed first
    // ---------------------------------------------------------------

    /// @notice The forwarders' addresses are known before they are deployed, so the proposals can
    /// be too. `checkBeacon` does not stop a batch that runs that early, because a call to an
    /// address without code succeeds. The first upgrade does: the running implementation refuses
    /// one that does not answer `proxiableUUID()`. Part A's Ethereum batch reverts as a whole, and
    /// passes once the forwarders are there.
    function test_l1_partA_RevertWhen_TheForwardersAreNotDeployed() external {
        (bool forked,, address[3] memory forwarders) = _prepare(true);
        if (!forked) return;
        Proxy[] memory proxies = _l1Proxies();
        address[] memory implsBefore = _implementations(proxies);

        bytes[3] memory code = _removeCode(forwarders);
        (bool ok,,) = _tryExecuteAsDao(_l1PartAActions(forwarders));
        assertFalse(ok, "part A executed without forwarders");
        _assertImplementations(proxies, implsBefore, "moved to an address without code");

        _restoreCode(forwarders, code);
        _executeAsDao(_l1PartAActions(forwarders));
        _assertAtForwarders(proxies, forwarders);
    }

    /// @notice The Taiko counterpart, for each part: the message stays RETRIABLE with no proxy
    /// moved, and anyone can retry it successfully once the forwarders are there.
    function test_l2_parts_stayRetriableUntilTheForwardersAreDeployed() external {
        (bool forked,, address[3] memory forwarders) = _prepare(false);
        if (!forked) return;
        Bridge bridge = Bridge(payable(L2.BRIDGE));

        for (uint256 part; part < 3; ++part) {
            Proxy[] memory proxies = _l2Proxies(part);
            address[] memory implsBefore = _implementations(proxies);
            IBridge.Message memory message = _l2Message(part, forwarders);
            string memory id = string.concat("part ", _partName(part));

            bytes[3] memory code = _removeCode(forwarders);
            Delivery memory delivery = _relay(message, true);
            assertEq(
                uint8(delivery.status),
                uint8(IBridge.Status.RETRIABLE),
                string.concat(id, ": not RETRIABLE")
            );
            _assertImplementations(proxies, implsBefore, "moved to an address without code");

            _restoreCode(forwarders, code);
            vm.prank(_STRANGER);
            bridge.retryMessage(message, false);
            assertEq(
                uint8(bridge.messageStatus(delivery.msgHash)),
                uint8(IBridge.Status.DONE),
                string.concat(id, ": retry did not finish the message")
            );
            _assertAtForwarders(proxies, forwarders);
        }
    }

    // ---------------------------------------------------------------
    // Why the batches use `upgradeTo`
    // ---------------------------------------------------------------

    /// @notice The legacy implementations run OpenZeppelin 4.9, whose `upgradeToAndCall` always
    /// delegatecalls the new implementation, even with empty data. With empty data that call is
    /// forwarded to a token implementation that takes neither Ether nor empty calldata, and the
    /// upgrade reverts. So a proxy that needs no initializer can only be moved with `upgradeTo`,
    /// which is what the batches do. Pinned on every one of the 22 Ethereum proxies.
    function test_l1_upgradeToAndCall_RevertWhen_DataIsEmpty() external {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(true);
        if (!forked) return;
        _assertEmptyUpgradeToAndCallReverts(c, _l1Proxies(), forwarders);
    }

    /// @notice The Taiko counterpart of `test_l1_upgradeToAndCall_RevertWhen_DataIsEmpty`, on
    /// every one of the 113 Taiko proxies.
    function test_l2_upgradeToAndCall_RevertWhen_DataIsEmpty() external {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(false);
        if (!forked) return;
        for (uint256 part; part < 3; ++part) {
            _assertEmptyUpgradeToAndCallReverts(c, _l2Proxies(part), forwarders);
        }
    }

    // ---------------------------------------------------------------
    // Forwarded tokens
    // ---------------------------------------------------------------

    /// @notice After part A, each of the 22 Ethereum tokens runs the implementation its vault
    /// names, and every ERC20, formerly version 1 or not, accepts a signed `permit`.
    function test_l1_forwardedTokens_runTheImplementationTheirVaultNames() external {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(true);
        if (!forked) return;
        _executeAsDao(_l1PartAActions(forwarders));
        _assertRunTheVaultsImplementation(c, _l1Proxies(), forwarders);
    }

    /// @notice The Taiko counterpart, after parts A, B and C, on all 113 tokens.
    function test_l2_forwardedTokens_runTheImplementationTheirVaultNames() external {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(false);
        if (!forked) return;
        for (uint256 part; part < 3; ++part) {
            _relayPart(part, forwarders, false);
            _assertRunTheVaultsImplementation(c, _l2Proxies(part), forwarders);
        }
    }

    /// @notice After part A, the owner can move each of the 22 Ethereum tokens off its forwarder,
    /// to the implementation the vault names, and back; nobody else can.
    function test_l1_partA_everyProxyCanLeaveItsForwarderAndReturn() external {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(true);
        if (!forked) return;
        _executeAsDao(_l1PartAActions(forwarders));
        _assertEveryProxyCanLeaveAndReturn(c, _l1Proxies(), forwarders);
    }

    /// @notice The same for the 19 ERC1155 tokens part A moves on Taiko.
    function test_l2_partA_everyProxyCanLeaveItsForwarderAndReturn() external {
        _rehearseLeaveAndReturn(0);
    }

    /// @notice The same for the 33 ERC20 tokens part B moves on Taiko.
    function test_l2_partB_everyProxyCanLeaveItsForwarderAndReturn() external {
        _rehearseLeaveAndReturn(1);
    }

    /// @notice The same for the 61 ERC721 tokens part C moves on Taiko.
    function test_l2_partC_everyProxyCanLeaveItsForwarderAndReturn() external {
        _rehearseLeaveAndReturn(2);
    }

    // ---------------------------------------------------------------
    // One vault upgrade switches every token
    // ---------------------------------------------------------------

    /// @notice What Proposal0030 is for. One `upgradeTo` on Ethereum's ERC20Vault switches every
    /// legacy BridgedERC20 and a token the vault deployed after Proposal0029 to the next
    /// implementation, with their state and balances intact.
    function test_l1_vaultUpgrade_switchesEveryErc20AtOnce() external {
        _rehearseVaultSwitch(true, Kind.ERC20);
    }

    /// @notice One `upgradeTo` on Ethereum's ERC721Vault switches every BridgedERC721.
    function test_l1_vaultUpgrade_switchesEveryErc721AtOnce() external {
        _rehearseVaultSwitch(true, Kind.ERC721);
    }

    /// @notice One `upgradeTo` on Taiko's ERC20Vault switches every BridgedERC20.
    function test_l2_vaultUpgrade_switchesEveryErc20AtOnce() external {
        _rehearseVaultSwitch(false, Kind.ERC20);
    }

    /// @notice One `upgradeTo` on Taiko's ERC721Vault switches every BridgedERC721.
    function test_l2_vaultUpgrade_switchesEveryErc721AtOnce() external {
        _rehearseVaultSwitch(false, Kind.ERC721);
    }

    /// @notice One `upgradeTo` on Taiko's ERC1155Vault switches every BridgedERC1155.
    function test_l2_vaultUpgrade_switchesEveryErc1155AtOnce() external {
        _rehearseVaultSwitch(false, Kind.ERC1155);
    }

    // ---------------------------------------------------------------
    // One token leaves its forwarder
    // ---------------------------------------------------------------

    /// @notice The owner can still run a single Ethereum ERC20 on an implementation of its own:
    /// the token leaves the forwarder, stops following the vault while its siblings keep
    /// following it, and returns. Targets that could not run a token are refused.
    function test_l1_singleErc20_leavesItsForwarderAndReturns() external {
        _rehearseSingleTokenExit(true, Kind.ERC20);
    }

    /// @notice The same for one Ethereum ERC721.
    function test_l1_singleErc721_leavesItsForwarderAndReturns() external {
        _rehearseSingleTokenExit(true, Kind.ERC721);
    }

    /// @notice The same for one Taiko ERC20.
    function test_l2_singleErc20_leavesItsForwarderAndReturns() external {
        _rehearseSingleTokenExit(false, Kind.ERC20);
    }

    /// @notice The same for one Taiko ERC721.
    function test_l2_singleErc721_leavesItsForwarderAndReturns() external {
        _rehearseSingleTokenExit(false, Kind.ERC721);
    }

    /// @notice The same for one Taiko ERC1155.
    function test_l2_singleErc1155_leavesItsForwarderAndReturns() external {
        _rehearseSingleTokenExit(false, Kind.ERC1155);
    }

    // ---------------------------------------------------------------
    // The vault stops naming an implementation
    // ---------------------------------------------------------------

    /// @notice If Ethereum's ERC20Vault named an address without code, every forwarded call would
    /// revert with `BTF_INVALID_IMPL` rather than succeed without doing anything, and the owner
    /// could still move a token to a working implementation: the forwarder's upgrade functions
    /// never ask the vault. Naming the forwarder itself fails the same way.
    function test_l1_erc20_ownerCanLeaveWhenTheVaultNamesNoImplementation() external {
        _rehearseBeaconFailure(true, Kind.ERC20);
    }

    /// @notice The same for Ethereum's ERC721Vault.
    function test_l1_erc721_ownerCanLeaveWhenTheVaultNamesNoImplementation() external {
        _rehearseBeaconFailure(true, Kind.ERC721);
    }

    /// @notice The same for Taiko's ERC20Vault.
    function test_l2_erc20_ownerCanLeaveWhenTheVaultNamesNoImplementation() external {
        _rehearseBeaconFailure(false, Kind.ERC20);
    }

    /// @notice The same for Taiko's ERC721Vault.
    function test_l2_erc721_ownerCanLeaveWhenTheVaultNamesNoImplementation() external {
        _rehearseBeaconFailure(false, Kind.ERC721);
    }

    /// @notice The same for Taiko's ERC1155Vault.
    function test_l2_erc1155_ownerCanLeaveWhenTheVaultNamesNoImplementation() external {
        _rehearseBeaconFailure(false, Kind.ERC1155);
    }

    // ---------------------------------------------------------------
    // Inventory
    // ---------------------------------------------------------------

    /// @notice Every contract Ethereum's vaults ever created is either a listed legacy proxy or a
    /// beacon proxy of its vault, and every listed proxy was created by its vault: no legacy
    /// token is left out of Proposal0030, and nothing else is in it.
    function test_l1_inventory_listsExactlyTheLegacyProxiesOfTheVaults() external {
        if (!_selectL1()) return;
        _assertInventory(_l1(), [uint256(13), 9, 0]);
    }

    /// @notice The Taiko counterpart of
    /// `test_l1_inventory_listsExactlyTheLegacyProxiesOfTheVaults`.
    function test_l2_inventory_listsExactlyTheLegacyProxiesOfTheVaults() external {
        if (!_selectL2()) return;
        _assertInventory(_l2(), [uint256(33), 61, 19]);
    }

    // ---------------------------------------------------------------
    // Dryruns
    // ---------------------------------------------------------------

    /// @notice What `P=0030A pnpm proposal:dryrun:l1` runs: part A's whole Ethereum batch,
    /// including the `sendMessage`, through the DAO controller's `dryrun`.
    function test_l1_dryrun_partA() external {
        if (!_selectL1()) return;
        Network memory c = _l1();
        _ensureProposal0029(c);
        bytes memory batch = abi.encode(_l1PartAActions(_forwarders(c)));

        vm.expectRevert(Controller.DryrunSucceeded.selector);
        MainnetDAOController(payable(L1.DAO_CONTROLLER)).dryrun(batch);
    }

    /// @notice What `P=0030x pnpm proposal:dryrun:l2` runs: each part's Taiko batch through the
    /// DelegateController's `dryrun`.
    function test_l2_dryrun_everyPart() external {
        if (!_selectL2()) return;
        Network memory c = _l2();
        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);

        for (uint256 part; part < 3; ++part) {
            (,, Controller.Action[] memory actions) =
                _harness(part).exposedBuildL2Actions(_asStruct(forwarders));
            vm.expectRevert(Controller.DryrunSucceeded.selector);
            Controller(payable(L2.DELEGATE_CONTROLLER)).dryrun(abi.encode(actions));
        }
    }

    // ---------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------

    /// @notice Part A's Ethereum batch, as the DAO executes it through the DAO controller, with
    /// every account and storage slot cold.
    /// forge-config: default.isolate = true
    function test_l1_gas_partA() external {
        (bool forked,, address[3] memory forwarders) = _prepare(true);
        if (!forked) return;
        Proposal0030GasMeter meter = new Proposal0030GasMeter();
        _assertIsolated(meter, forwarders[0]);

        Controller.Action[] memory actions = _l1PartAActions(forwarders);
        bytes memory execute = abi.encodeCall(MainnetDAOController.execute, (abi.encode(actions)));
        // The DAO is the caller, so only the DAO is warm; the controller is charged cold.
        uint256 used = meter.measure(L1.DAO, L1.DAO_CONTROLLER, execute, _addresses(L1.DAO));
        _assertAtForwarders(_l1Proxies(), forwarders);

        console2.log("Ethereum block", block.number);
        console2.log("part A: actions on Ethereum (with sendMessage)", actions.length);
        console2.log("part A: execute(bytes) calldata bytes", execute.length);
        console2.log("part A: gas used by the DAO controller's execute", used);
        console2.log("EIP-7825 transaction gas cap", _TX_GAS_CAP);

        // The plugin's `execute`, which makes this call, also reads the payload from storage.
        // The batch itself must leave most of the transaction for that.
        assertLe(used * 4, _TX_GAS_CAP, "part A's Ethereum batch uses over a quarter of the cap");
    }

    /// @notice Part A's Taiko batch with every proxy cold, against the invocation budget its
    /// message gives it.
    /// forge-config: default.isolate = true
    function test_l2_gas_partA() external {
        _measureL2Part(0);
    }

    /// @notice Part B's Taiko batch with every proxy cold, against its invocation budget.
    /// forge-config: default.isolate = true
    function test_l2_gas_partB() external {
        _measureL2Part(1);
    }

    /// @notice Part C's Taiko batch with every proxy cold, against its invocation budget.
    /// forge-config: default.isolate = true
    function test_l2_gas_partC() external {
        _measureL2Part(2);
    }

    /// @notice What forwarding costs the users of a token: one ERC20 `transfer` of a live Taiko
    /// token before Proposal0030, behind the forwarder, and on the same implementation without
    /// the forwarder, next to a beacon proxy the vault deploys. Logged, not asserted.
    /// forge-config: default.isolate = true
    function test_l2_gas_transferThroughTheForwarder() external {
        if (!_selectL2()) return;
        Network memory c = _l2();
        Proposal0030GasMeter meter = new Proposal0030GasMeter();
        _assertIsolated(meter, L2.ERC20_VAULT);

        address token = Tokens.l2Erc20V1()[1];
        address sender = makeAddr("Proposal0030 sender");
        address recipient = makeAddr("Proposal0030 recipient");
        // Cold and warm gas of one transfer on: the legacy implementation, the forwarder, the
        // vault's implementation without the forwarder, and a beacon proxy of the vault.
        uint256[2][4] memory gas;

        // Both hold the token throughout, so every transfer measured rewrites two non-zero
        // balances and the measurements differ only in the code that runs.
        _mintAsVault(token, Kind.ERC20, L2.ERC20_VAULT, sender, 0, 1000);
        _mintAsVault(token, Kind.ERC20, L2.ERC20_VAULT, recipient, 0, 1000);
        gas[0] = _measureTransfer(meter, token, sender, recipient);

        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);
        _relayPart(1, forwarders, false);
        gas[1] = _measureTransfer(meter, token, sender, recipient);

        address direct = IBeacon(L2.ERC20_VAULT).implementation();
        vm.prank(c.controller);
        UUPSUpgradeable(token).upgradeTo(direct);
        gas[2] = _measureTransfer(meter, token, sender, recipient);

        assertEq(IERC20(token).balanceOf(sender), 400, "sender balance");
        assertEq(IERC20(token).balanceOf(recipient), 1600, "recipient balance");

        // A token the vault deploys since Proposal0029 asks the vault too.
        address canonical = makeAddr("Proposal0030 canonical token");
        address fresh = _bridgeIn(c, Kind.ERC20, canonical, sender, 0, 1000);
        _bridgeIn(c, Kind.ERC20, canonical, recipient, 0, 1000);
        gas[3] = _measureTransfer(meter, fresh, sender, recipient);

        console2.log("Taiko block", block.number);
        console2.log("token", token);
        console2.log("transfer, legacy implementation: cold", gas[0][0]);
        console2.log("transfer, legacy implementation: warm", gas[0][1]);
        console2.log("transfer, behind the forwarder: cold", gas[1][0]);
        console2.log("transfer, behind the forwarder: warm", gas[1][1]);
        console2.log("transfer, same implementation without the forwarder: cold", gas[2][0]);
        console2.log("transfer, same implementation without the forwarder: warm", gas[2][1]);
        console2.log("transfer, beacon proxy of the vault: cold", gas[3][0]);
        console2.log("transfer, beacon proxy of the vault: warm", gas[3][1]);
        console2.log("forwarding overhead: cold", gas[1][0] - gas[2][0]);
        console2.log("forwarding overhead: warm", gas[1][1] - gas[2][1]);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Forks one chain and brings it to the state Proposal0030 requires: Proposal0029
    /// executed and the forwarders deployed.
    function _prepare(bool _onL1)
        private
        returns (bool forked_, Network memory c_, address[3] memory forwarders_)
    {
        forked_ = _onL1 ? _selectL1() : _selectL2();
        if (!forked_) return (false, c_, forwarders_);
        c_ = _onL1 ? _l1() : _l2();
        _ensureProposal0029(c_);
        forwarders_ = _forwarders(c_);
    }

    /// @dev `_prepare`, then the batch that moves the chain's proxies of one standard.
    function _scene(bool _onL1, Kind _kind) private returns (bool forked_, Scene memory s_) {
        (forked_, s_.c, s_.forwarders) = _prepare(_onL1);
        if (!forked_) return (false, s_);
        s_.kind = _kind;
        s_.vault = s_.c.vaults[uint256(_kind)];
        s_.forwarder = s_.forwarders[uint256(_kind)];
        s_.legacy = _moveLegacyProxies(s_.c, _kind, s_.forwarders);
        s_.token = s_.legacy[0].addr;
        s_.sibling = s_.legacy[s_.legacy.length - 1].addr;
        assertEq(EssentialContract(s_.vault).owner(), s_.c.controller, "vault owner");
    }

    /// @dev Takes the code of the three forwarders away, as if they were not deployed yet.
    function _removeCode(address[3] memory _forwarders_) private returns (bytes[3] memory code_) {
        for (uint256 k; k < 3; ++k) {
            code_[k] = _forwarders_[k].code;
            vm.etch(_forwarders_[k], "");
        }
    }

    /// @dev Undoes `_removeCode`.
    function _restoreCode(address[3] memory _forwarders_, bytes[3] memory _code) private {
        for (uint256 k; k < 3; ++k) {
            vm.etch(_forwarders_[k], _code[k]);
        }
    }

    /// @dev Runs the chain's deploy script in the state the chain is in, and again once its vaults
    /// are beacons, when it finds the forwarders deployed and leaves them as they are.
    function _rehearseDeployScript(Network memory _c) private {
        bool executed = _proposal0029Executed(_c);
        address[3] memory forwarders = _deployForwarders(_c);
        _assertForwarders(_c, forwarders);

        if (!executed) {
            // Deployed before Proposal0029, a forwarder has nothing to forward to yet, and its
            // guard says so.
            for (uint256 k; k < 3; ++k) {
                vm.expectRevert(bytes(""));
                BridgedTokenForwarder(payable(forwarders[k])).checkBeacon(_c.vaults[k]);
            }
            _executeProposal0029(_c);
        }

        _assertVaultsAreBeacons(_c, !executed);
        for (uint256 k; k < 3; ++k) {
            BridgedTokenForwarder(payable(forwarders[k])).checkBeacon(_c.vaults[k]);
        }

        // The script also runs once the vaults are beacons.
        _assertForwarders(_c, _deployForwarders(_c));
    }

    function _rehearseL2Part(uint256 _part, uint256 _proxyCount) private {
        if (!_selectL2()) return;
        Network memory c = _l2();
        _ensureProposal0029(c);
        address[3] memory forwarders = _forwarders(c);

        Proxy[] memory proxies = _l2Proxies(_part);
        assertEq(proxies.length, _proxyCount, "Taiko proxies of the part");
        _assertInitVersion(proxies);
        TokenState[] memory stateBefore = _snapshot(proxies);

        Delivery memory delivery = _relayPart(_part, forwarders, true);

        // Besides the proxies, one slot changes: the bridge records the message as done.
        SlotChange[] memory carried = _assertOnlyForwardingWrites(
            delivery.accesses, c, proxies, stateBefore, forwarders, _addresses(L2.BRIDGE)
        );
        assertEq(carried.length, 1, "slots changed outside the proxies");
        assertEq(carried[0].account, L2.BRIDGE, "not the bridge");
        assertEq(carried[0].valueBefore, bytes32(0), "message status before");
        assertEq(
            carried[0].valueAfter, bytes32(uint256(uint8(IBridge.Status.DONE))), "message status"
        );
        _assertForwarded(c, proxies, stateBefore, forwarders);

        console2.log("Taiko block", block.number);
        console2.log(
            string.concat("part ", _partName(_part), ": proxies moved on Taiko"), proxies.length
        );
        console2.log("processMessage gas", delivery.gasUsed);
    }

    /// @dev One part's Taiko batch, built with forwarders in the wrong places, fails at its guard
    /// both ways it can be run: invoked on the DelegateController it reverts with
    /// `BTF_BEACON_MISMATCH`, and relayed through the bridge its message stays RETRIABLE. Neither
    /// touches a proxy of the part.
    function _assertL2PartStoppedByMismatch(
        Network memory _c,
        uint256 _part,
        address[3] memory _swapped
    )
        private
    {
        Proxy[] memory proxies = _l2Proxies(_part);
        uint256 kind = uint256(proxies[0].kind);
        IBridge.Message memory message = _l2Message(_part, _swapped);
        string memory id = string.concat("part ", _partName(_part));

        (bool ok, bytes memory ret, Vm.AccountAccess[] memory accesses) =
            _tryInvokeAsBridge(message);
        assertFalse(ok, string.concat(id, ": executed with swapped forwarders"));
        assertEq(
            ret,
            _wrapped(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector),
            string.concat(id, ": revert")
        );
        _assertStoppedAtGuard(accesses, _swapped[kind], _c.vaults[kind], proxies);

        Delivery memory delivery = _relay(message, true);
        assertEq(
            uint8(delivery.status),
            uint8(IBridge.Status.RETRIABLE),
            string.concat(id, ": not RETRIABLE")
        );
        assertEq(
            uint8(delivery.reason),
            uint8(IBridge.StatusReason.INVOCATION_FAILED),
            string.concat(id, ": reason")
        );
        _assertStoppedAtGuard(delivery.accesses, _swapped[kind], _c.vaults[kind], proxies);
    }

    /// @dev `_forwarders_` with two entries trading places: 0 swaps ERC20 and ERC721, 1 swaps
    /// ERC20 and ERC1155, 2 swaps ERC721 and ERC1155.
    function _transposed(
        address[3] memory _forwarders_,
        uint256 _swap
    )
        private
        pure
        returns (address[3] memory swapped_)
    {
        (uint256 i, uint256 j) = _swap == 0 ? (0, 1) : _swap == 1 ? (0, 2) : (1, 2);
        swapped_ = [_forwarders_[0], _forwarders_[1], _forwarders_[2]];
        (swapped_[i], swapped_[j]) = (_forwarders_[j], _forwarders_[i]);
    }

    /// @dev A custom error without arguments as a controller reports it when an action fails
    /// with it.
    function _wrapped(bytes4 _error) private pure returns (bytes memory) {
        return abi.encodeWithSelector(LibBytes.INNER_ERROR.selector, abi.encodePacked(_error));
    }

    function _rehearseHoldings(uint256 _part) private {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(false);
        if (!forked) return;
        Proxy[] memory proxies = _l2Proxies(_part);
        _seedHoldings(c, proxies);
        _relayPart(_part, forwarders, false);
        _assertAtForwarders(proxies, forwarders);
        _assertHoldingsUsable(proxies);
    }

    function _rehearseLeaveAndReturn(uint256 _part) private {
        (bool forked, Network memory c, address[3] memory forwarders) = _prepare(false);
        if (!forked) return;
        _relayPart(_part, forwarders, false);
        _assertEveryProxyCanLeaveAndReturn(c, _l2Proxies(_part), forwarders);
    }

    /// @dev From a legacy implementation, `upgradeToAndCall(forwarder, "")` reverts on every proxy
    /// given and leaves it where it was, while the call the batch makes for the same proxy, sent
    /// by the same owner to the same forwarder, passes.
    function _assertEmptyUpgradeToAndCallReverts(
        Network memory _c,
        Proxy[] memory _proxies,
        address[3] memory _forwarders_
    )
        private
    {
        bytes memory delegateCallFailed =
            abi.encodeWithSignature("Error(string)", "Address: low-level delegate call failed");
        for (uint256 i; i < _proxies.length; ++i) {
            address token = _proxies[i].addr;
            address forwarder = _forwarders_[uint256(_proxies[i].kind)];
            address implBefore = _implementationOf(token);
            string memory id = vm.toString(token);
            assertTrue(implBefore != forwarder, string.concat(id, ": already forwarded"));

            (bool ok, bytes memory ret) = _callAs(
                _c.controller,
                token,
                abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (forwarder, ""))
            );
            assertFalse(ok, string.concat(id, ": upgradeToAndCall with empty data passed"));
            assertEq(ret, delegateCallFailed, string.concat(id, ": revert"));
            assertEq(_implementationOf(token), implBefore, string.concat(id, ": moved"));

            vm.prank(_c.controller);
            if (_proxies[i].init2) {
                UUPSUpgradeable(token)
                    .upgradeToAndCall(forwarder, abi.encodeCall(BridgedERC20V2.init2, ()));
            } else {
                UUPSUpgradeable(token).upgradeTo(forwarder);
            }
            assertEq(_implementationOf(token), forwarder, string.concat(id, ": not moved"));
        }
    }

    function _rehearseVaultSwitch(bool _onL1, Kind _kind) private {
        (bool forked, Scene memory s) = _scene(_onL1, _kind);
        if (!forked) return;
        address holder = makeAddr("Proposal0030 holder");
        address canonical = makeAddr("Proposal0030 canonical token");

        // A token the vault deploys now is a beacon proxy of the vault, as every bridged token
        // since Proposal0029. It is deployed by the vault itself, for an inbound transfer.
        address fresh = _bridgeIn(s.c, _kind, canonical, holder, 1, 1000);
        assertEq(
            vm.load(fresh, _BEACON_SLOT),
            bytes32(uint256(uint160(s.vault))),
            "the fresh token is not a beacon proxy of the vault"
        );
        assertEq(vm.load(fresh, _IMPL_SLOT), bytes32(0), "the fresh token has its own logic");
        assertEq(_indexOf(s.legacy, fresh), s.legacy.length, "the fresh token is a listed proxy");

        // The holder holds some of every legacy token as well.
        uint256[] memory held = _fund(s, holder);
        TokenState[] memory stateBefore = _snapshot(s.legacy);
        TokenState memory freshBefore = _read(fresh, _kind);
        _assertMarkers(s.legacy, fresh, false, 0);

        // The next token implementation, and a vault implementation that names it.
        address nextTokenImpl = _deployMarked(_kind, s.vault, _MARKER_NEXT);
        _upgradeVaultInOneCall(s, _deployVaultImplementation(s.c, _kind, nextTokenImpl));
        assertEq(IBeacon(s.vault).implementation(), nextTokenImpl, "vault names another token");

        // Every token runs it, where and as it was.
        _assertMarkers(s.legacy, fresh, true, _MARKER_NEXT);
        _assertForwarded(s.c, s.legacy, stateBefore, s.forwarders);
        for (uint256 i; i < s.legacy.length; ++i) {
            address token = s.legacy[i].addr;
            assertEq(
                _balanceOf(token, _kind, holder, _probeId(token)),
                held[i],
                string.concat(vm.toString(token), ": balance")
            );
        }
        _assertSameState(freshBefore, _read(fresh, _kind), "fresh token");
        assertEq(
            vm.load(fresh, _BEACON_SLOT), bytes32(uint256(uint160(s.vault))), "fresh token beacon"
        );
        assertEq(
            _balanceOf(fresh, _kind, holder, 1), _kind == Kind.ERC721 ? 1 : 1000, "fresh balance"
        );

        // And the vault keeps minting the fresh token on the next implementation.
        uint256 balanceBefore = _balanceOf(fresh, _kind, holder, 2);
        assertEq(_bridgeIn(s.c, _kind, canonical, holder, 2, 500), fresh, "a second token");
        assertEq(
            _balanceOf(fresh, _kind, holder, 2),
            balanceBefore + (_kind == Kind.ERC721 ? 1 : 500),
            "fresh token balance after a second transfer"
        );
        console2.log("legacy tokens switched by one vault upgrade", s.legacy.length);
    }

    /// @dev The vault's owner upgrades the vault, in one call, and that call changes one storage
    /// slot on the whole chain: the vault's implementation slot. No token is written.
    function _upgradeVaultInOneCall(Scene memory _s, address _nextVaultImpl) private {
        vm.startStateDiffRecording();
        vm.prank(_s.c.controller);
        UUPSUpgradeable(_s.vault).upgradeTo(_nextVaultImpl);
        SlotChange[] memory changes = _netStorageChanges(vm.stopAndReturnStateDiff());

        assertEq(changes.length, 1, "the vault upgrade changed more than one slot");
        assertEq(changes[0].account, _s.vault, "the vault upgrade wrote another account");
        assertEq(changes[0].slot, _IMPL_SLOT, "the vault upgrade wrote another slot");
        assertEq(changes[0].valueAfter, bytes32(uint256(uint160(_nextVaultImpl))), "vault logic");
    }

    /// @dev Mints a little of every legacy token to `_holder`, as the vault, and returns what the
    /// holder then holds of each.
    function _fund(Scene memory _s, address _holder) private returns (uint256[] memory held_) {
        held_ = new uint256[](_s.legacy.length);
        for (uint256 i; i < _s.legacy.length; ++i) {
            address token = _s.legacy[i].addr;
            // A token that is migrating out mints nothing; its balance stays zero.
            bool mintable = _s.kind != Kind.ERC20 || !BridgedERC20V2(token).isMigratingOut();
            if (mintable) _mintAsVault(token, _s.kind, _s.vault, _holder, _probeId(token), 5);
            held_[i] = _balanceOf(token, _s.kind, _holder, _probeId(token));
            assertEq(held_[i] != 0, mintable, string.concat(vm.toString(token), ": probe mint"));
        }
    }

    /// @dev A token id for probe mints, apart from the one `_assertMintAndBurnPermissions` uses.
    function _probeId(address _token) private pure returns (uint256) {
        return uint256(keccak256(abi.encode("Proposal0030 probe", _token)));
    }

    /// @dev Whether every legacy token and the fresh one answer `proposal0030Marker()`, and what.
    function _assertMarkers(
        Proxy[] memory _legacy,
        address _fresh,
        bool _answers,
        uint256 _expected
    )
        private
        view
    {
        for (uint256 i; i < _legacy.length; ++i) {
            _assertMarker(_legacy[i].addr, _answers, _expected);
        }
        _assertMarker(_fresh, _answers, _expected);
    }

    function _assertMarker(address _token, bool _answers, uint256 _expected) private view {
        (bool answers, uint256 marker) = _markerOf(_token);
        string memory id = vm.toString(_token);
        assertEq(answers, _answers, string.concat(id, ": answers the marker"));
        assertEq(marker, _expected, string.concat(id, ": marker"));
    }

    function _rehearseSingleTokenExit(bool _onL1, Kind _kind) private {
        (bool forked, Scene memory s) = _scene(_onL1, _kind);
        if (!forked) return;
        TokenState memory stateBefore = _read(s.token, _kind);
        address own = _deployMarked(_kind, s.vault, _MARKER_OWN);

        // Only the token's owner: not a stranger, and not the vault the token follows.
        _assertUpgradeDenied(s.token, _STRANGER, own);
        _assertUpgradeDenied(s.token, s.vault, own);
        _assertRefusedTargets(s);

        // The owner moves this one token to an implementation of its own.
        vm.expectEmit(s.token);
        emit IERC1967.Upgraded(own);
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeTo(own);
        assertEq(_implementationOf(s.token), own, "token did not leave");
        _assertMarker(s.token, true, _MARKER_OWN);
        _assertSameState(stateBefore, _read(s.token, _kind), "token on its own implementation");
        assertEq(_implementationOf(s.sibling), s.forwarder, "sibling left with it");
        _assertMarker(s.sibling, false, 0);

        // A vault upgrade now reaches the sibling, and not the token that left.
        address next = _deployMarked(_kind, s.vault, _MARKER_NEXT);
        address nextVaultImpl = _deployVaultImplementation(s.c, _kind, next);
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.vault).upgradeTo(nextVaultImpl);
        _assertMarker(s.sibling, true, _MARKER_NEXT);
        _assertMarker(s.token, true, _MARKER_OWN);

        // The owner brings the token back, through the `upgradeTo` of the implementation it runs,
        // and it follows the vault again.
        vm.expectEmit(s.token);
        emit IERC1967.Upgraded(s.forwarder);
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeTo(s.forwarder);
        assertEq(_implementationOf(s.token), s.forwarder, "token did not return");
        _assertMarker(s.token, true, _MARKER_NEXT);
        _assertSameState(stateBefore, _read(s.token, _kind), "token back behind the forwarder");

        // The forwarder's `upgradeToAndCall` moves the token and runs the call on the new
        // implementation, as the owner.
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeToAndCall(own, abi.encodeCall(EssentialContract.pause, ()));
        assertEq(_implementationOf(s.token), own, "token did not leave with a call");
        assertTrue(EssentialContract(s.token).paused(), "the call did not run");
        assertFalse(EssentialContract(s.sibling).paused(), "the call ran on the sibling");

        vm.prank(s.c.controller);
        EssentialContract(s.token).unpause();
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeTo(s.forwarder);
        _assertSameState(stateBefore, _read(s.token, _kind), "token back a second time");
        _assertMintAndBurnPermissions(s.token, _kind, s.vault);
    }

    /// @dev The owner cannot point a forwarded token at an address that could not run it: one
    /// without code, or a contract that is not a UUPS implementation, such as another proxy or
    /// the vault.
    function _assertRefusedTargets(Scene memory _s) private {
        (bool ok, bytes memory ret) = _callAs(
            _s.c.controller,
            _s.token,
            abi.encodeCall(UUPSUpgradeable.upgradeTo, (makeAddr("Proposal0030 no code")))
        );
        assertFalse(ok, "moved to an address without code");
        assertEq(ret.length, 0, "revert data for an address without code");

        address[2] memory notUups = [_s.sibling, _s.vault];
        for (uint256 i; i < notUups.length; ++i) {
            vm.expectRevert("ERC1967Upgrade: new implementation is not UUPS");
            vm.prank(_s.c.controller);
            UUPSUpgradeable(_s.token).upgradeTo(notUups[i]);
        }
        assertEq(_implementationOf(_s.token), _s.forwarder, "moved to a refused target");
    }

    function _rehearseBeaconFailure(bool _onL1, Kind _kind) private {
        (bool forked, Scene memory s) = _scene(_onL1, _kind);
        if (!forked) return;
        address healthy = IBeacon(s.vault).implementation();
        TokenState memory stateBefore = _read(s.token, _kind);
        bytes memory invalidImpl =
            abi.encodeWithSelector(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);

        // The vault names an address without code. A delegatecall there would succeed and do
        // nothing; the forwarder reverts instead, for reads and writes alike.
        vm.mockCall(
            s.vault,
            abi.encodeCall(IBeacon.implementation, ()),
            abi.encode(makeAddr("Proposal0030 no code"))
        );
        _assertForwardedCallsFail(s, s.token, invalidImpl);
        _assertForwardedCallsFail(s, s.sibling, invalidImpl);
        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);
        BridgedTokenForwarder(payable(s.forwarder)).checkBeacon(s.vault);

        // The owner, and nobody else, still moves the token to a working implementation.
        _assertUpgradeDenied(s.token, _STRANGER, healthy);
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeTo(healthy);
        assertEq(_implementationOf(s.token), healthy, "token did not leave");
        _assertSameState(stateBefore, _read(s.token, _kind), "token off the forwarder");
        _assertForwardedCallsFail(s, s.sibling, invalidImpl);

        // The vault names its implementation again: the sibling answers, and the token returns.
        vm.clearMockedCalls();
        _read(s.sibling, _kind);
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeTo(s.forwarder);
        _assertSameState(stateBefore, _read(s.token, _kind), "token back behind the forwarder");

        // The vault names the forwarder itself. Forwarding there would go round in a circle
        // until the gas ran out; the forwarder refuses, and so does its guard.
        vm.mockCall(s.vault, abi.encodeCall(IBeacon.implementation, ()), abi.encode(s.forwarder));
        _assertForwardedCallsFail(s, s.token, invalidImpl);
        _assertForwardedCallsFail(s, s.sibling, invalidImpl);
        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);
        BridgedTokenForwarder(payable(s.forwarder)).checkBeacon(s.vault);
        vm.clearMockedCalls();
        _assertSameState(stateBefore, _read(s.token, _kind), "token after the circle");

        // The vault does not answer at all: forwarded calls revert as the vault does, and the
        // owner can leave all the same.
        vm.mockCallRevert(s.vault, abi.encodeCall(IBeacon.implementation, ()), "");
        _assertForwardedCallsFail(s, s.token, "");
        vm.prank(s.c.controller);
        UUPSUpgradeable(s.token).upgradeTo(healthy);
        _assertSameState(stateBefore, _read(s.token, _kind), "token off the forwarder again");
        vm.clearMockedCalls();
    }

    /// @dev A read, a second read and a write to `_token` all revert with exactly `_revertData`.
    function _assertForwardedCallsFail(
        Scene memory _s,
        address _token,
        bytes memory _revertData
    )
        private
    {
        string memory id = vm.toString(_token);
        (bool ok, bytes memory ret) = _token.staticcall(abi.encodeWithSignature("name()"));
        assertFalse(ok, string.concat(id, ": name() answered"));
        assertEq(ret, _revertData, string.concat(id, ": name() revert"));

        (ok, ret) = _token.staticcall(abi.encodeWithSignature("owner()"));
        assertFalse(ok, string.concat(id, ": owner() answered"));
        assertEq(ret, _revertData, string.concat(id, ": owner() revert"));

        (ok, ret) = _callAs(_s.c.controller, _token, abi.encodeCall(EssentialContract.pause, ()));
        assertFalse(ok, string.concat(id, ": pause() passed"));
        assertEq(ret, _revertData, string.concat(id, ": pause() revert"));
    }

    /// @dev Walks every address each vault has created, from the vault's nonce. A created
    /// contract is either a beacon proxy of its vault, which needs no forwarder, or a legacy
    /// proxy, which must be listed. Every listed proxy must be found.
    /// @param _expected The legacy proxies each vault has created, as listed today.
    function _assertInventory(Network memory _c, uint256[3] memory _expected) private view {
        string[3] memory names = ["ERC20Vault", "ERC721Vault", "ERC1155Vault"];
        for (uint256 k; k < 3; ++k) {
            address vault = _c.vaults[k];
            Proxy[] memory listed =
                _c.isL1 ? _ofKind(_l1Proxies(), Kind(k)) : _l2Proxies(_l2PartOf(Kind(k)));
            uint256 nonce = vm.getNonce(vault);
            uint256 legacy;
            uint256 beaconProxies;

            for (uint256 n; n < nonce; ++n) {
                address created = vm.computeCreateAddress(vault, n);
                string memory id = string.concat(_c.name, " ", names[k], " nonce ", vm.toString(n));
                if (created.code.length == 0) {
                    // A contract's nonce starts at 1 since EIP-161, so only nonce 0 can be unused.
                    assertEq(n, 0, string.concat(id, ": created contract has no code"));
                    continue;
                }

                bytes32 beacon = vm.load(created, _BEACON_SLOT);
                if (beacon != bytes32(0)) {
                    assertEq(
                        beacon, bytes32(uint256(uint160(vault))), string.concat(id, ": beacon")
                    );
                    assertEq(
                        _indexOf(listed, created), listed.length, string.concat(id, ": listed")
                    );
                    ++beaconProxies;
                    continue;
                }

                assertTrue(
                    _implementationOf(created) != address(0), string.concat(id, ": no proxy")
                );
                assertLt(
                    _indexOf(listed, created),
                    listed.length,
                    string.concat(
                        id, ": legacy proxy missing from Proposal0030: ", vm.toString(created)
                    )
                );
                ++legacy;
            }

            // Created addresses are distinct, and so are the listed ones: equal counts mean that
            // the vault created every listed proxy.
            assertEq(legacy, listed.length, string.concat(names[k], ": a listed proxy is not its"));
            assertEq(legacy, _expected[k], string.concat(names[k], ": legacy proxies"));
            console2.log(string.concat(_c.name, " ", names[k], ": nonce"), nonce);
            console2.log(
                string.concat(_c.name, " ", names[k], ": legacy proxies, all listed"), legacy
            );
            console2.log(string.concat(_c.name, " ", names[k], ": beacon proxies"), beaconProxies);
        }
    }

    /// @dev The gas of two transfers of 100 from `_sender` to `_recipient` made in one
    /// transaction: the first finds every account and slot cold, the second finds them warm.
    function _measureTransfer(
        Proposal0030GasMeter _meter,
        address _token,
        address _sender,
        address _recipient
    )
        private
        returns (uint256[2] memory gas_)
    {
        (gas_[0], gas_[1]) = _meter.measureTwice(
            _sender, _token, abi.encodeCall(IERC20.transfer, (_recipient, 100)), new address[](0)
        );
    }

    /// @dev The gas tests need forge's isolation, in which every call the test makes is a
    /// transaction of its own. Then an account is cold again in each call; without it, the second
    /// read below would be warm and every measurement in the test too low.
    function _assertIsolated(Proposal0030GasMeter _meter, address _account) private {
        assertGe(_meter.accountAccessGas(_account), 2600, "account not cold in a first call");
        assertGe(_meter.accountAccessGas(_account), 2600, "gas tests must run isolated");
    }

    /// @dev Measures one part's Taiko batch as the bridge invokes it: `onMessageInvocation` on the
    /// DelegateController, called by the bridge, with every proxy, forwarder, vault and
    /// implementation cold. Only the bridge and the DelegateController are warm, as they are when
    /// the bridge makes the call. The bridge context the DelegateController reads back is mocked,
    /// which leaves out the roughly 1,000 gas of that warm call.
    function _measureL2Part(uint256 _part) private {
        (bool forked,, address[3] memory forwarders) = _prepare(false);
        if (!forked) return;
        Proposal0030GasMeter meter = new Proposal0030GasMeter();
        _assertIsolated(meter, forwarders[0]);

        IBridge.Message memory message = _l2Message(_part, forwarders);
        (,, Controller.Action[] memory actions) =
            _harness(_part).exposedBuildL2Actions(_asStruct(forwarders));
        uint256 budget = message.gasLimit
            - Bridge(payable(L2.BRIDGE)).getMessageMinGasLimit(message.data.length);

        vm.mockCall(
            L2.BRIDGE,
            abi.encodeCall(IBridge.context, ()),
            abi.encode(IBridge.Context(keccak256("Proposal0030"), L1.DAO_CONTROLLER, 1))
        );
        uint256 used = meter.measure(
            L2.BRIDGE,
            L2.DELEGATE_CONTROLLER,
            message.data,
            _addresses(L2.BRIDGE, L2.DELEGATE_CONTROLLER)
        );
        vm.clearMockedCalls();
        _assertAtForwarders(_l2Proxies(_part), forwarders);

        string memory id = string.concat("part ", _partName(_part));
        console2.log("Taiko block", block.number);
        console2.log(string.concat(id, ": L2 actions"), actions.length);
        console2.log(string.concat(id, ": message data bytes"), message.data.length);
        console2.log(string.concat(id, ": message gas limit"), message.gasLimit);
        console2.log(string.concat(id, ": invocation budget"), budget);
        console2.log(string.concat(id, ": gas used"), used);
        console2.log(string.concat(id, ": headroom x100"), budget * 100 / used);

        assertLe(used * 2, budget, string.concat(id, ": less than 2x headroom"));
        assertLt(message.gasLimit, _TX_GAS_CAP, string.concat(id, ": gas limit above the cap"));
    }
}
