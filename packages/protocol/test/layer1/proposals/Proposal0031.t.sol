// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0031 } from "script/layer1/proposals/Proposal0031.s.sol";
import { IInbox } from "src/layer1/core/iface/IInbox.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { ComposeVerifier } from "src/layer1/verifiers/compose/ComposeVerifier.sol";
import { Controller } from "src/shared/governance/Controller.sol";

contract Proposal0031Harness is Proposal0031 {
    function exposedBuildL1Actions() external pure returns (Controller.Action[] memory actions_) {
        return buildL1Actions();
    }
}

contract Proposal0031Test is Test {
    // The same two addresses as the constants in `Proposal0031.s.sol`, written out as literals so
    // an edit to a constant there cannot be mirrored here.
    address internal constant DEPLOYED_SGX_AND_ZK_VERIFIER =
        0x07F6EaF2006728d4166542Df6FD0BB88D73F5B35;
    address internal constant DEPLOYED_MAINNET_INBOX_NEW_IMPL =
        0x568cd772d8d8e0893105C45F4946a032C0A34406;

    /// @dev The implementation Proposal0026 installed, which this proposal replaces.
    address internal constant LIVE_INBOX_IMPL = 0xA18431d42C8dF9778905fBEa912aCF1881b49D2e;

    /// @dev After the deployment in block 26,582,150, while the proxy still runs `LIVE_INBOX_IMPL`.
    uint256 internal constant DEFAULT_L1_FORK_BLOCK = 26_582_200;

    /// @dev EIP-1967 implementation slot.
    bytes32 internal constant IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    Proposal0031Harness internal proposal;

    function setUp() external {
        proposal = new Proposal0031Harness();
    }

    function test_buildL1Actions_UpgradesTheInboxToTheDeployedImplementation() external view {
        assertEq(proposal.SGX_AND_ZK_VERIFIER(), DEPLOYED_SGX_AND_ZK_VERIFIER);

        Controller.Action[] memory actions = proposal.exposedBuildL1Actions();
        assertEq(actions.length, 1);
        assertEq(
            abi.encode(actions[0]), abi.encode(_upgradeAction(DEPLOYED_MAINNET_INBOX_NEW_IMPL))
        );
    }

    /// @dev Rehearses the upgrade on a mainnet fork. Skipped unless `L1_FORK_URL` is set, because
    /// CI configures no RPC endpoints:
    ///
    ///   L1_FORK_URL=<l1 rpc> FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0031Test -vv
    ///
    /// Forks `DEFAULT_L1_FORK_BLOCK` so the rehearsal still runs after the proposal executes; this
    /// needs an archive RPC. Set `L1_FORK_BLOCK` to use another pre-upgrade block.
    /// `--fork-block-number` does not select the block of the fork this test creates.
    function test_fork_UpgradeRequiresAnSgxProof() external {
        string memory url = vm.envOr("L1_FORK_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, "L1_FORK_URL is not set");
            return;
        }
        vm.makePersistent(address(proposal));
        vm.createSelectFork(url, vm.envOr("L1_FORK_BLOCK", DEFAULT_L1_FORK_BLOCK));

        assertEq(_implementationOf(L1.INBOX), LIVE_INBOX_IMPL, "inbox is not pre-upgrade");
        assertEq(Ownable(L1.INBOX).owner(), L1.DAO_CONTROLLER);

        address verifier = DEPLOYED_SGX_AND_ZK_VERIFIER;
        address newImpl = DEPLOYED_MAINNET_INBOX_NEW_IMPL;
        Controller.Action memory action = proposal.exposedBuildL1Actions()[0];

        // The live sub-verifiers, each in its own slot, so their trusted IDs carry over.
        ComposeVerifier compose = ComposeVerifier(verifier);
        assertEq(compose.sgxGethVerifier(), L1.SGXGETH_VERIFIER);
        assertEq(compose.sgxRethVerifier(), L1.SGXRETH_VERIFIER);
        assertEq(compose.risc0RethVerifier(), L1.RISC0_RETH_VERIFIER);
        assertEq(compose.sp1RethVerifier(), L1.SP1_RETH_VERIFIER);

        IInbox inbox = IInbox(L1.INBOX);
        IInbox.Config memory configBefore = inbox.getConfig();
        assertEq(configBefore.proofVerifier, L1.ZK_REQUIRED_VERIFIER);
        bytes memory stateBefore = abi.encode(inbox.getCoreState());
        bytes32 slot0Before = vm.load(L1.INBOX, 0);

        vm.prank(L1.DAO_CONTROLLER);
        (bool ok,) = action.target.call{ value: action.value }(action.data);
        assertTrue(ok, "upgrade reverted");

        assertEq(_implementationOf(L1.INBOX), newImpl);
        assertEq(Ownable(L1.INBOX).owner(), L1.DAO_CONTROLLER);
        assertEq(vm.load(L1.INBOX, 0), slot0Before, "initializer slot changed");
        assertEq(abi.encode(inbox.getCoreState()), stateBefore, "core state changed");

        IInbox.Config memory configAfter = inbox.getConfig();
        assertEq(configAfter.proofVerifier, verifier);
        configAfter.proofVerifier = configBefore.proofVerifier;
        assertEq(abi.encode(configAfter), abi.encode(configBefore), "another config field changed");

        // Mock the four live sub-verifiers to accept any proof, so only the combination rule
        // decides. The replaced verifier takes RISC0 + SP1; the new one requires an SGX proof.
        _mockSubVerifiersAccept();
        bytes memory zkOnly = _proof(
            ComposeVerifier.VerifierType.RISC0_RETH, ComposeVerifier.VerifierType.SP1_RETH
        );
        IProofVerifier(L1.ZK_REQUIRED_VERIFIER).verifyProof(0, bytes32(0), zkOnly);
        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        IProofVerifier(verifier).verifyProof(0, bytes32(0), zkOnly);
        IProofVerifier(verifier)
            .verifyProof(
                0,
                bytes32(0),
                _proof(ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.SP1_RETH)
            );
    }

    function _mockSubVerifiersAccept() private {
        bytes memory selector = abi.encodePacked(IProofVerifier.verifyProof.selector);
        vm.mockCall(L1.SGXGETH_VERIFIER, selector, "");
        vm.mockCall(L1.SGXRETH_VERIFIER, selector, "");
        vm.mockCall(L1.RISC0_RETH_VERIFIER, selector, "");
        vm.mockCall(L1.SP1_RETH_VERIFIER, selector, "");
    }

    function _implementationOf(address _proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(_proxy, IMPL_SLOT))));
    }

    function _upgradeAction(address _newImpl) private pure returns (Controller.Action memory) {
        return Controller.Action({
            target: L1.INBOX, value: 0, data: abi.encodeCall(UUPSUpgradeable.upgradeTo, (_newImpl))
        });
    }

    function _proof(
        ComposeVerifier.VerifierType _first,
        ComposeVerifier.VerifierType _second
    )
        private
        pure
        returns (bytes memory)
    {
        ComposeVerifier.SubProof[] memory subProofs = new ComposeVerifier.SubProof[](2);
        subProofs[0] = ComposeVerifier.SubProof({ verifierId: _first, proof: "" });
        subProofs[1] = ComposeVerifier.SubProof({ verifierId: _second, proof: "" });
        return abi.encode(subProofs);
    }
}
