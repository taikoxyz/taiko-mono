// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0028Assertions } from "./Proposal0028.t.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibBytes } from "src/shared/libs/LibBytes.sol";

/// @notice Local EVM rehearsal at finalized mainnet block 26,533,663; never broadcasts.
/// @dev Opt in with L1_FORK_URL. Historical default needs archive access; set L1_FORK_BLOCK
/// to an explicitly recorded fresh finalized block when using public recent-state endpoints.
contract Proposal0028ForkTest is Proposal0028Assertions {
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @notice Applies the exact committed payload as each live target's DAO owner.
    function test_l1_RotatesTrustAndDeletesOnlyInstanceThree() external {
        if (!_fork()) return;
        _assertState(true, false, true);
        bytes32 beforeConfig = _configHash();
        Controller.Action[] memory actions = _committedActions();
        assertEq(abi.encode(actions), abi.encode(_expectedActions()));
        _executeAsDao(actions);
        _assertState(false, true, false);
        assertEq(_configHash(), beforeConfig, "owner/router/implementation/policy/config drift");
    }

    /// @notice Every proposed mutation rejects a caller other than its live owner.
    function test_l1_RevertWhen_NonOwnerCallsAnyAction() external {
        if (!_fork()) return;
        _assertState(true, false, true);
        Controller.Action[] memory actions = _committedActions();
        for (uint256 i; i < actions.length; ++i) {
            vm.prank(address(0xBEEF));
            (bool success,) = actions[i].target.call(actions[i].data);
            assertFalse(success, "non-owner mutation accepted");
        }
        _assertState(true, false, true);
    }

    /// @notice The real controller's permissionless local dryrun succeeds then rolls back all writes.
    function test_l1_ControllerDryrunRollsBackTrustAndInstanceDeletion() external {
        if (!_fork()) return;
        _assertState(true, false, true);
        bytes32 beforeConfig = _configHash();
        Controller.Action[] memory actions = _committedActions();
        vm.expectRevert(Controller.DryrunSucceeded.selector);
        Controller(payable(DAO_CONTROLLER)).dryrun(abi.encode(actions));
        _assertState(true, false, true);
        assertEq(_configHash(), beforeConfig);
    }

    /// @notice Deployed verifiers reject absent deletions and a second batch without state drift.
    function test_l1_RevertWhen_ReplayingBatchOrDeletingAbsentInstance() external {
        if (!_fork()) return;
        _assertState(true, false, true);
        Controller.Action[] memory actions = _committedActions();
        bytes32 beforeConfig = _configHash();
        _executeAsDao(actions);
        _assertState(false, true, false);
        bytes4 expectedError = bytes4(keccak256("SGX_INVALID_INSTANCE()"));

        for (uint256 i = 18; i < 20; ++i) {
            vm.prank(DAO_CONTROLLER);
            (bool success, bytes memory reason) = actions[i].target.call(actions[i].data);
            assertFalse(success, "absent instance deletion accepted");
            assertEq(reason, abi.encodePacked(expectedError), "unexpected deletion failure");
        }
        (bool replaySuccess, bytes memory replayReason) =
            DAO_CONTROLLER.call(abi.encodeCall(Controller.dryrun, (abi.encode(actions))));
        assertFalse(replaySuccess);
        assertEq(
            replayReason,
            abi.encodeWithSelector(LibBytes.INNER_ERROR.selector, abi.encodePacked(expectedError)),
            "batch replay did not fail on absent instance"
        );
        _assertState(false, true, false);
        assertEq(_configHash(), beforeConfig, "failed replay/deletion changed configuration");
    }

    /// @dev Executes only local-fork calls, impersonating the existing DAO owner.
    function _executeAsDao(Controller.Action[] memory _actions) private {
        for (uint256 i; i < _actions.length; ++i) {
            vm.prank(DAO_CONTROLLER);
            (bool success, bytes memory reason) = _actions[i].target.call(_actions[i].data);
            if (!success) assembly { revert(add(reason, 32), mload(reason)) }
        }
    }

    /// @dev Creates a read-only public RPC fork, or explicitly skips when not configured.
    function _fork() private returns (bool forked_) {
        string memory url = vm.envOr("L1_FORK_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return false;
        }
        uint256 forkBlock = vm.envOr("L1_FORK_BLOCK", uint256(26_533_663));
        vm.createSelectFork(url, forkBlock);
        assertEq(block.chainid, 1);
        assertEq(block.number, forkBlock);
        return true;
    }

    /// @dev Checks old/new trust, instance retirement, and already-retired historical identities.
    function _assertState(
        bool _oldTrusted,
        bool _newTrusted,
        bool _instanceActive
    )
        private
        view
    {
        Controller.Action[] memory expected = _expectedActions();
        for (uint256 i; i < 18; ++i) {
            bytes memory data = expected[i].data;
            bytes32 key;
            assembly { key := mload(add(data, 36)) }
            string memory getter = i < 4
                ? "isImageTrusted(bytes32)"
                : i < 12 ? "isProgramTrusted(bytes32)" : "trustedUserMrEnclave(bytes32)";
            (bool ok, bytes memory result) =
                expected[i].target.staticcall(abi.encodeWithSignature(getter, key));
            assertTrue(ok);
            bool oldValue = i < 2 || (i >= 4 && i < 8) || (i >= 12 && i < 15);
            assertEq(abi.decode(result, (bool)), oldValue ? _oldTrusted : _newTrusted);
        }
        for (uint256 i = 18; i < 20; ++i) {
            IProposal0028Instance verifier = IProposal0028Instance(expected[i].target);
            assertEq(verifier.nextInstanceId(), 4, "registration counter changed");
            for (uint256 id; id < 4; ++id) {
                (address addr, uint64 since) = verifier.instances(id);
                if (id == 3 && _instanceActive) {
                    assertEq(
                        addr,
                        i == 18
                            ? address(0x4671851681a276f8beb88d998F10be21b8E5ac95)
                            : address(0x538432c550cC507d429C84Aa05c2D63b0CA5fE55),
                        "instance 3 differs from the reviewed registration"
                    );
                    assertGt(since, 0);
                } else {
                    assertEq(addr, address(0));
                    assertEq(since, 0);
                }
            }
        }
        _assertDisabled(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            hex"43f9405f5a818b4c7dc80e9ba85d55492c20c263c67238724e3982f76d15a158e501210b"
        );
        _assertDisabled(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            hex"43f9405f9cfcc1b34a98853c3c5873a4d456726e528246f7f03a4ea35f27c2543aa6e7f0"
        );
        _assertDisabled(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            hex"43f9405fd6ab71c22201c23ef512b706f2e2d720f6da1b559fb76834aa9d4e35276f6e10"
        );
        _assertDisabled(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            hex"43f9405fdd9b8abff96c409ae2418edfb51d893ea2bd10f4873a0226f17a6998c1afc1b7"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de1200ad090221a8fa0f09e1be7a53feb67be010f01310d4b2314a69d10152ee1ce0"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de12568481106a3e83c23c37cf4a3feb67be008780984352c8c514d3a20252ee1ce0"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de12000b11691352e55fcf64f62620cefaa700161600093f2751032fe71ea912264d"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de120588b48954b957f36c9ec4c40cefaa7000b0b00024fc9d44065fce3d2912264d"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de120025425c22e827507428a3d9c7b0f89635be5462f34bb6780563e3d6086be7c7"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de1212a12e113a09d41d05147b387b0f89632df2a3174d2ed9e00ac7c7ac086be7c7"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de120051ac1d9e8cfd4196e37f9cfefd08e9b0f7ce653bad4634cd1ee84b71ca3be6"
        );
        _assertDisabled(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            hex"0c74de1228d60ecf233f50655c6ff39f6fd08e9b07be73296eb518d31a3dd09671ca3be6"
        );
        _assertDisabled(
            0x0ffa4A625ED9DB32B70F99180FD00759fc3e9261,
            hex"54e219135f7da556f3b75dcc71465030e1b7274e82df9e9120c0b3eaf5bb76246a514005"
        );
        _assertDisabled(
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            hex"54e219133564b6a30089fcb3e2f69c19b22d23f84ce148387cd7a15f5c1df165b2ae5847"
        );
        _assertDisabled(
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            hex"54e21913ae2c7b92b2a71238226cb624ecd1171b66bf943cc372314affca0e6748ccecdf"
        );
    }

    /// @dev Keeps historical programs untrusted on both sides of the transition.
    function _assertDisabled(address _target, bytes memory _data) private view {
        (bool ok, bytes memory result) = _target.staticcall(_data);
        assertTrue(ok);
        assertFalse(abi.decode(result, (bool)));
    }

    /// @dev Hashes sequential configuration slots and implementation pointers on every target.
    /// Allowlist entries are stored at hashed mapping slots and are deliberately excluded.
    function _configHash() private view returns (bytes32 hash_) {
        address[6] memory targets = [
            address(0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b),
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0x0ffa4A625ED9DB32B70F99180FD00759fc3e9261,
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            0x41e79EB4F03aBB5DF8716B759528dc5d8f6a84Ee,
            0x9D3C595BFf6Ff7D2b2CbdEcF94aD917eB2fCFFd8
        ];
        for (uint256 i; i < targets.length; ++i) {
            (bool ownerOk, bytes memory owner) =
                targets[i].staticcall(abi.encodeWithSignature("owner()"));
            assertTrue(ownerOk);
            assertEq(abi.decode(owner, (address)), DAO_CONTROLLER);
            hash_ =
                keccak256(abi.encode(hash_, targets[i].codehash, vm.load(targets[i], _IMPL_SLOT)));
            for (uint256 slot; slot < 32; ++slot) {
                hash_ = keccak256(abi.encode(hash_, vm.load(targets[i], bytes32(slot))));
            }
        }
        (bool ok, bytes memory router) =
            targets[0].staticcall(abi.encodeWithSignature("riscoGroth16Verifier()"));
        assertTrue(ok);
        assertEq(abi.decode(router, (address)), address(0x8EaB2D97Dfce405A1692a21b3ff3A172d593D319));
        hash_ = keccak256(abi.encode(hash_, router));
        bytes32 signer = 0x48fa5bbad91d274735d238715913c8712a7505bb6d0dd832764bedb46d587013;
        for (uint256 i = 2; i < 4; ++i) {
            (bool signerOk, bytes memory signerTrust) = targets[i]
            .staticcall(abi.encodeWithSignature("trustedUserMrSigner(bytes32)", signer));
            assertTrue(signerOk);
            assertTrue(abi.decode(signerTrust, (bool)));
            hash_ = keccak256(abi.encode(hash_, signerTrust));
        }
    }
}

interface IProposal0028Instance {
    function nextInstanceId() external view returns (uint256);
    function instances(uint256 _id) external view returns (address addr_, uint64 validSince_);
}
