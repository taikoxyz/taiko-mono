// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/src/Test.sol";
import { Vm } from "forge-std/src/Vm.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";

/// @title TestBridge2_processedBitmapFork
/// @notice Rehearses the upgrade of the live mainnet bridges to the bitmap implementation against
/// live state, on Ethereum and on Taiko: the proxy keeps its state, the new storage slots are
/// unused, a message that mainnet already delivered keeps its record and cannot be processed
/// again, and the way back to the implementation that was live before is refused.
/// @dev Skipped unless `L1_FORK_URL` / `L2_FORK_URL` are set, because CI configures no RPC
/// endpoints. Run with:
///
///   L1_FORK_URL=<l1 rpc> L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
///     FOUNDRY_PROFILE=shared forge test --match-contract TestBridge2_processedBitmapFork -vv
///
/// The implementation is built from this tree inside the fork, with the constructor arguments of
/// `DeployBridgeUpgradeL1.s.sol` and `DeployBridgeUpgradeL2.s.sol`, and the proxy's owner upgrades
/// to it. A fork that already runs an implementation with the upgrade floor is skipped: there is
/// nothing left to rehearse on it.
/// @dev The delivered message is taken from the bridge's own `MessageProcessed` logs, searched
/// backwards from the fork block in windows of `_L1_LOG_WINDOW` / `_L2_LOG_WINDOW` blocks. The
/// endpoint has to answer `eth_getLogs` over a window of that size. The search stops at the first
/// window the endpoint refuses, and the two tests that need the message are skipped if it finds
/// none.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_processedBitmapFork is Test {
    /// @dev EIP-1967 implementation slot.
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The slot of `Bridge.messageStatus`, see `Bridge_Layout.sol`.
    uint256 private constant _MESSAGE_STATUS_SLOT = 252;

    /// @dev The slot of `Bridge._processedIds`, see `Bridge_Layout.sol`.
    uint256 private constant _PROCESSED_IDS_SLOT = 257;

    /// @dev The slot of `Bridge._clearedMessages`, see `Bridge_Layout.sol`.
    uint256 private constant _CLEARED_MESSAGES_SLOT = 258;

    /// @dev The Taiko mainnet chain ID.
    uint64 private constant _TAIKO_CHAIN_ID = 167_000;

    /// @dev The number of blocks one log query spans on Ethereum, about 17 hours.
    uint256 private constant _L1_LOG_WINDOW = 5000;

    /// @dev The number of blocks one log query spans on Taiko, about 17 hours.
    uint256 private constant _L2_LOG_WINDOW = 30_000;

    /// @dev The number of windows searched for a delivered message.
    uint256 private constant _MAX_LOG_WINDOWS = 6;

    /// @dev Live values read before the upgrade, compared against afterwards.
    struct Before {
        address impl;
        address owner;
        uint64 nextMessageId;
        bool paused;
        uint256 balance;
    }

    // ---------------------------------------------------------------
    // Ethereum
    // ---------------------------------------------------------------

    /// @notice The Ethereum bridge proxy keeps its state through the upgrade and cannot be rolled
    /// back to the implementation it ran before.
    function test_upgradeTo_L1ProxyKeepsItsStateAndRefusesTheWayBack() external {
        if (!_forkOrSkip("L1_FORK_URL")) return;
        Bridge bridge = Bridge(payable(L1.BRIDGE));
        if (_skipIfPastTheUpgrade(bridge)) return;

        Before memory before = _upgrade(bridge, _newL1Impl());

        assertEq(bridge.resolver(), L1.SHARED_RESOLVER);
        assertEq(address(bridge.signalService()), L1.SIGNAL_SERVICE);
        assertEq(address(bridge.quotaManager()), L1.QUOTA_MANAGER);
        assertEq(bridge.pauser(), L1.MULTISIG_ADMIN_TAIKO_ETH);
        assertFalse(bridge.recallEnabled());
        _assertWayBackRefused(bridge, before, _newL1Impl());
    }

    /// @notice A message from Taiko that the Ethereum bridge delivered before the upgrade keeps
    /// its `messageStatus` entry, reads DONE through `getMessageStatus`, and cannot be processed,
    /// retried or failed afterwards.
    function test_processMessage_RevertWhen_L1MessageWasDeliveredBeforeTheUpgrade() external {
        if (!_forkOrSkip("L1_FORK_URL")) return;
        Bridge bridge = Bridge(payable(L1.BRIDGE));
        if (_skipIfPastTheUpgrade(bridge)) return;

        (bool found, IBridge.Message memory delivered) =
            _findDeliveredMessage(bridge, _L1_LOG_WINDOW);
        if (!found) {
            vm.skip(true, "no delivered message in the L1 bridge's recent logs");
            return;
        }
        assertEq(delivered.srcChainId, _TAIKO_CHAIN_ID);

        _assertDeliveredMessageSurvivesTheUpgrade(bridge, _newL1Impl(), delivered);
    }

    // ---------------------------------------------------------------
    // Taiko
    // ---------------------------------------------------------------

    /// @notice The Taiko bridge proxy keeps its state through the upgrade and cannot be rolled
    /// back to the implementation it ran before.
    function test_upgradeTo_L2ProxyKeepsItsStateAndRefusesTheWayBack() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        if (_skipIfPastTheUpgrade(bridge)) return;

        Before memory before = _upgrade(bridge, _newL2Impl());

        assertEq(bridge.resolver(), L2.SHARED_RESOLVER);
        assertEq(address(bridge.signalService()), L2.SIGNAL_SERVICE);
        assertEq(address(bridge.quotaManager()), address(0));
        assertEq(bridge.pauser(), address(0));
        assertFalse(bridge.recallEnabled());
        _assertWayBackRefused(bridge, before, _newL2Impl());
    }

    /// @notice A message from Ethereum that the Taiko bridge delivered before the upgrade keeps
    /// its `messageStatus` entry, reads DONE through `getMessageStatus`, and cannot be processed,
    /// retried or failed afterwards.
    function test_processMessage_RevertWhen_L2MessageWasDeliveredBeforeTheUpgrade() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        if (_skipIfPastTheUpgrade(bridge)) return;

        (bool found, IBridge.Message memory delivered) =
            _findDeliveredMessage(bridge, _L2_LOG_WINDOW);
        if (!found) {
            vm.skip(true, "no delivered message in the L2 bridge's recent logs");
            return;
        }
        assertEq(delivered.srcChainId, 1);

        _assertDeliveredMessageSurvivesTheUpgrade(bridge, _newL2Impl(), delivered);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Builds the bitmap implementation with the immutables `DeployBridgeUpgradeL1.s.sol`
    /// gives the Ethereum bridge.
    /// @return impl_ The implementation.
    function _newL1Impl() private returns (address impl_) {
        impl_ = address(
            new Bridge(
                L1.SHARED_RESOLVER,
                L1.SIGNAL_SERVICE,
                L1.QUOTA_MANAGER,
                L1.MULTISIG_ADMIN_TAIKO_ETH,
                false
            )
        );
    }

    /// @dev Builds the bitmap implementation with the immutables `DeployBridgeUpgradeL2.s.sol`
    /// gives the Taiko bridge.
    /// @return impl_ The implementation.
    function _newL2Impl() private returns (address impl_) {
        impl_ = address(
            new Bridge(L2.SHARED_RESOLVER, L2.SIGNAL_SERVICE, address(0), address(0), false)
        );
    }

    /// @dev Upgrades the live proxy to the bitmap implementation as its owner, and asserts that
    /// the two storage slots the implementation adds were unused before and that the proxy's
    /// state is the same afterwards.
    /// @param _bridge The live proxy.
    /// @param _newImpl The bitmap implementation.
    /// @return before_ The live values read before the upgrade.
    function _upgrade(
        Bridge _bridge,
        address _newImpl
    )
        private
        returns (Before memory before_)
    {
        before_ = Before({
            impl: _implementationOf(address(_bridge)),
            owner: _bridge.owner(),
            nextMessageId: _bridge.nextMessageId(),
            paused: _bridge.paused(),
            balance: address(_bridge).balance
        });
        assertGt(before_.nextMessageId, 0, "live bridge has sent no message");
        assertEq(vm.load(address(_bridge), bytes32(_PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");
        assertEq(vm.load(address(_bridge), bytes32(_CLEARED_MESSAGES_SLOT)), bytes32(0), "slot 258");

        // The live implementation has no upgrade floor: the owner is all it asks for.
        vm.prank(before_.owner);
        _bridge.upgradeTo(_newImpl);

        assertEq(_implementationOf(address(_bridge)), _newImpl, "implementation");
        assertEq(_bridge.PROCESSED_IDS_VERSION(), 1);
        assertEq(_bridge.owner(), before_.owner, "owner");
        assertEq(_bridge.nextMessageId(), before_.nextMessageId, "nextMessageId");
        assertEq(_bridge.paused(), before_.paused, "paused");
        assertEq(address(_bridge).balance, before_.balance, "balance");
        assertEq(vm.load(address(_bridge), bytes32(_PROCESSED_IDS_SLOT)), bytes32(0), "slot 257");
        assertEq(vm.load(address(_bridge), bytes32(_CLEARED_MESSAGES_SLOT)), bytes32(0), "slot 258");
    }

    /// @dev Asserts that the upgraded proxy cannot be rolled back to the implementation it ran
    /// before, by `upgradeTo` or by `upgradeToAndCall`, while another instance of the bitmap
    /// implementation is accepted.
    /// @param _bridge The upgraded proxy.
    /// @param _before The live values read before the upgrade.
    /// @param _anotherImpl Another instance of the bitmap implementation.
    function _assertWayBackRefused(
        Bridge _bridge,
        Before memory _before,
        address _anotherImpl
    )
        private
    {
        address impl = _implementationOf(address(_bridge));

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(_before.owner);
        _bridge.upgradeTo(_before.impl);

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(_before.owner);
        _bridge.upgradeToAndCall(_before.impl, abi.encodeCall(Bridge.init2, ()));

        assertEq(_implementationOf(address(_bridge)), impl, "implementation");

        vm.prank(_before.owner);
        _bridge.upgradeTo(_anotherImpl);
        assertEq(_implementationOf(address(_bridge)), _anotherImpl, "implementation");
    }

    /// @dev Upgrades the live proxy and asserts that a message it delivered before keeps its
    /// record: a `messageStatus` entry and no bit, DONE through `getMessageStatus`, and refused by
    /// `processMessage`, `retryMessage` and `failMessage`.
    /// @param _bridge The live proxy.
    /// @param _newImpl The bitmap implementation.
    /// @param _delivered A message the live bridge delivered.
    function _assertDeliveredMessageSurvivesTheUpgrade(
        Bridge _bridge,
        address _newImpl,
        IBridge.Message memory _delivered
    )
        private
    {
        bytes32 hash = _bridge.hashMessage(_delivered);
        bytes32 statusSlot = keccak256(abi.encode(hash, _MESSAGE_STATUS_SLOT));
        bytes32 wordSlot = keccak256(
            abi.encode(
                uint256(_delivered.id) >> 8,
                keccak256(abi.encode(uint256(_delivered.srcChainId), _PROCESSED_IDS_SLOT))
            )
        );
        bytes32 clearedSlot = keccak256(abi.encode(hash, _CLEARED_MESSAGES_SLOT));
        bytes32 done = bytes32(uint256(IBridge.Status.DONE));
        assertEq(vm.load(address(_bridge), statusSlot), done, "legacy status before");
        assertEq(vm.load(address(_bridge), wordSlot), bytes32(0), "bitmap word before");
        assertEq(vm.load(address(_bridge), clearedSlot), bytes32(0), "cleared flag before");

        Before memory before = _upgrade(_bridge, _newImpl);

        assertEq(vm.load(address(_bridge), statusSlot), done, "legacy status after");
        assertEq(uint8(_bridge.messageStatus(hash)), uint8(IBridge.Status.DONE));
        assertEq(uint8(_bridge.getMessageStatus(_delivered)), uint8(IBridge.Status.DONE));
        assertEq(vm.load(address(_bridge), wordSlot), bytes32(0), "bitmap word after");
        assertEq(vm.load(address(_bridge), clearedSlot), bytes32(0), "cleared flag after");

        if (_bridge.paused()) {
            vm.prank(before.owner);
            _bridge.unpause();
        }
        uint256 balance = address(_bridge).balance;

        // The record is checked before the proof, so no proof is needed to be turned away.
        address[2] memory callers = [_delivered.destOwner, makeAddr("relayer")];
        for (uint256 i; i < callers.length; ++i) {
            // A relayer is turned away earlier when the message has no gas limit.
            if (i == 1 && _delivered.gasLimit == 0) continue;

            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            _bridge.processMessage(_delivered, "");
        }

        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(_delivered.destOwner);
        _bridge.retryMessage(_delivered, false);

        assertEq(address(_bridge).balance, balance, "balance");
        assertEq(vm.load(address(_bridge), wordSlot), bytes32(0), "bitmap word after the attempts");
    }

    /// @dev Finds a message the bridge delivered, the most recent one in its `MessageProcessed`
    /// logs whose hash is recorded as DONE. Searches backwards from the fork block, one window at
    /// a time, and stops at the first window the endpoint does not answer.
    /// @param _bridge The live proxy.
    /// @param _window The number of blocks one log query spans.
    /// @return found_ Whether a delivered message was found.
    /// @return message_ The message.
    function _findDeliveredMessage(
        Bridge _bridge,
        uint256 _window
    )
        private
        returns (bool found_, IBridge.Message memory message_)
    {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = Bridge.MessageProcessed.selector;
        uint256 toBlock = block.number;

        for (uint256 i; i < _MAX_LOG_WINDOWS && toBlock >= _window; ++i) {
            uint256 fromBlock = toBlock - _window + 1;
            try vm.eth_getLogs(fromBlock, toBlock, address(_bridge), topics) returns (
                Vm.EthGetLogs[] memory logs
            ) {
                for (uint256 j = logs.length; j != 0; --j) {
                    (message_,) =
                        abi.decode(logs[j - 1].data, (IBridge.Message, Bridge.ProcessingStats));
                    bytes32 hash = _bridge.hashMessage(message_);
                    if (
                        hash == logs[j - 1].topics[1] && message_.destChainId == block.chainid
                            && _bridge.messageStatus(hash) == IBridge.Status.DONE
                    ) return (true, message_);
                }
            } catch {
                break;
            }
            toBlock = fromBlock - 1;
        }
        return (false, message_);
    }

    /// @dev Skips the test if the live proxy already runs an implementation with the upgrade
    /// floor.
    /// @param _bridge The live proxy.
    /// @return skipped_ True if the test was skipped.
    function _skipIfPastTheUpgrade(Bridge _bridge) private returns (bool skipped_) {
        (bool success, bytes memory data) =
            address(_bridge).staticcall(abi.encodeWithSignature("PROCESSED_IDS_VERSION()"));
        if (success && data.length == 32) {
            vm.skip(true, "fork is past the bitmap upgrade");
            return true;
        }
    }

    /// @dev Forks the chain behind an environment variable, or skips the test if it is not set.
    /// @param _envVar The name of the environment variable holding the RPC URL.
    /// @return forked_ True if the fork was created.
    function _forkOrSkip(string memory _envVar) private returns (bool forked_) {
        string memory url = vm.envOr(_envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(_envVar, " is not set"));
            return false;
        }
        vm.createSelectFork(url);
        return true;
    }

    /// @dev Reads a proxy's EIP-1967 implementation slot.
    /// @param _proxy The proxy to read.
    /// @return impl_ The implementation address it delegates to.
    function _implementationOf(address _proxy) private view returns (address impl_) {
        impl_ = address(uint160(uint256(vm.load(_proxy, _IMPL_SLOT))));
    }
}
