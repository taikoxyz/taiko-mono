// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0030ForkBase } from "./Proposal0030ForkBase.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { console2 } from "forge-std/src/console2.sol";
import {
    DeployProposal0030ForwardersL1
} from "script/layer1/mainnet/DeployProposal0030ForwardersL1.s.sol";
import {
    DeployProposal0030ForwardersL2
} from "script/layer2/mainnet/DeployProposal0030ForwardersL2.s.sol";
import { DeployProposal0030Forwarders } from "script/shared/DeployProposal0030Forwarders.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibBytes } from "src/shared/libs/LibBytes.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @notice Rehearses Proposal0030's three parts against live Ethereum and Taiko state, through the
/// contracts that will execute them: the DAO controller on Ethereum, and the bridge and the
/// DelegateController on Taiko. `Proposal0030.t.sol` pins the encoding without an RPC.
/// @dev Skipped unless `L1_FORK_URL` (Ethereum tests) or `L2_FORK_URL` (Taiko tests) is set. Every
/// test forks the latest block. Proposal0030 requires Proposal0029: where that has not executed
/// on the forked chain, a test executes Proposal0029's own batch first and logs that it did.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030ForkTest is Proposal0030ForkBase {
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

        // Besides the proxies, only the bridge and its signal service change: they take the
        // message that carries the Taiko batch.
        _assertOnlyForwardingWrites(
            accesses, c, proxies, stateBefore, forwarders, _addresses(L1.BRIDGE, L1.SIGNAL_SERVICE)
        );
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

    /// @notice Part B on Taiko points the 32 BridgedERC20 proxies at their forwarder, brings the 15
    /// version-1 ones to initializer version 2, and writes nothing else.
    function test_l2_partB_pointsEveryProxyAtItsForwarderAndWritesNothingElse() external {
        _rehearseL2Part(1, 32);
    }

    /// @notice Part C on Taiko points the 61 BridgedERC721 proxies at their forwarder and writes
    /// nothing else.
    function test_l2_partC_pointsEveryProxyAtItsForwarderAndWritesNothingElse() external {
        _rehearseL2Part(2, 61);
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
    function test_l2_partsAandC_RevertWhen_TheErc721AndErc1155ForwardersAreSwapped() external {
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
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Runs the chain's deploy script whether or not the forwarder constants are recorded,
    /// in the state the chain is in, and again once its vaults are beacons.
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

        // Besides the proxies, only the bridge changes: it records the message as done.
        _assertOnlyForwardingWrites(
            delivery.accesses, c, proxies, stateBefore, forwarders, _addresses(L2.BRIDGE)
        );
        _assertForwarded(c, proxies, stateBefore, forwarders);

        console2.log("Taiko block", block.number);
        console2.log(string.concat("part ", _partName(_part), ": proxies moved on Taiko"), proxies.length);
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

        (bool ok, bytes memory ret, Vm.AccountAccess[] memory accesses) = _tryInvokeAsBridge(message);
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
}
