// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

/// @dev A stand-in recipient the test configures: whether it rejects the invocation, and what it
/// answers to `inNonReentrant()`, the view the bridge asks a token vault for after a failed
/// relayed invocation.
contract LockReportingRecipient is IMessageInvocable {
    bool public shouldRevert;
    bool public locked;
    uint256 public invocations;

    function setShouldRevert(bool _shouldRevert) external {
        shouldRevert = _shouldRevert;
    }

    function setLocked(bool _locked) external {
        locked = _locked;
    }

    function onMessageInvocation(bytes calldata) external payable {
        if (shouldRevert) revert INVOCATION_REJECTED();
        ++invocations;
    }

    function inNonReentrant() external view returns (bool) {
        return locked;
    }

    error INVOCATION_REJECTED();
}

/// @dev A stand-in recipient that rejects every invocation.
abstract contract RejectingRecipient is IMessageInvocable {
    function onMessageInvocation(bytes calldata) external payable {
        revert INVOCATION_REJECTED();
    }

    error INVOCATION_REJECTED();
}

/// @dev Answers `inNonReentrant()` with a 32-byte word that is not a bool: 2, the raw value
/// EssentialContract keeps in its lock slot while the lock is held.
contract RejectingRecipient_NonBoolLockView is RejectingRecipient {
    function inNonReentrant() external pure returns (uint256) {
        return 2;
    }
}

/// @dev Its `inNonReentrant()` burns all the gas it is given. It would answer true if it ever
/// got to the end, so it only counts as not locked because the gas runs out first.
contract RejectingRecipient_SpinningLockView is RejectingRecipient {
    function inNonReentrant() external view returns (bool) {
        while (gasleft() != 0) { }
        return true;
    }
}

/// @dev Its `inNonReentrant()` fails, and the revert data it leaves behind is the ABI encoding of
/// true. Only the failure of the call tells that apart from a real answer.
contract RejectingRecipient_LockViewRevertingWithTrue is RejectingRecipient {
    function inNonReentrant() external pure returns (bool locked_) {
        locked_ = true;
        assembly ("memory-safe") {
            mstore(0x00, locked_)
            revert(0x00, 0x20)
        }
    }
}

/// @dev A recipient built on EssentialContract the way the vaults are: it runs behind a proxy and
/// its `onMessageInvocation` is non-reentrant. `enter` is a second non-reentrant function, which
/// calls its caller back, so that a test can make a call while the recipient's lock is held.
contract NonReentrantRecipient is EssentialContract, IMessageInvocable {
    uint256 public invocations;

    function init(address _owner) external initializer {
        __Essential_init(_owner);
    }

    function enter(bytes calldata _callback) external nonReentrant {
        (bool succeeded,) = msg.sender.call(_callback);
        if (!succeeded) revert CALLBACK_FAILED();
    }

    function onMessageInvocation(bytes calldata) external payable nonReentrant {
        ++invocations;
    }

    error CALLBACK_FAILED();
}

/// @dev A relayer that relays a message from inside a non-reentrant function of the message's
/// recipient. It keeps how `processMessage` ended: that it returned, or what it reverted with.
/// It accepts Ether, so a fee paid to it arrives.
contract ReenteringRelayer {
    Bridge private immutable _bridge;
    bool public processMessageReturned;
    bytes public processMessageRevertData;

    constructor(Bridge _bridgeAddress) {
        _bridge = _bridgeAddress;
    }

    function relayFromInside(
        NonReentrantRecipient _recipient,
        IBridge.Message calldata _message
    )
        external
    {
        _recipient.enter(abi.encodeCall(this.relay, (_message)));
    }

    function relay(IBridge.Message calldata _message) external {
        try _bridge.processMessage(_message, "") {
            processMessageReturned = true;
        } catch (bytes memory revertData) {
            processMessageRevertData = revertData;
        }
    }

    receive() external payable { }
}

/// @dev Regression tests for the lock check in `Bridge.processMessage`. When a relayed invocation
/// fails, the bridge asks the recipient through `inNonReentrant()` whether its reentrancy lock is
/// held, but only if the recipient is one of this chain's token vaults: the address the resolver
/// returns for `erc20_vault`, `erc721_vault` or `erc1155_vault`. If the vault answers true, the
/// call reverts with `B_RECIPIENT_LOCKED` and the message stays NEW. Any other recipient is not
/// asked, whatever it would answer. Every other failed invocation is recorded as RETRIABLE as
/// before, and the relayer is paid.
/// @dev Boundary: no real vault and no token takes part. A vault here is a contract the test
/// registers in the resolver under one of the three names, with `_registerVault`. A generic
/// recipient is one the test does not register.
/// - Two tests use `NonReentrantRecipient`, a proxied contract built on EssentialContract that a
/// relaying contract really re-enters. It is registered as `erc20_vault` in the first and not
/// registered in the second.
/// - Every other recipient is a stand-in that answers `inNonReentrant()` as the test tells it to
/// and is never entered reentrantly. The stand-ins are always registered.
/// The harness runs `SignalService_WithoutProofVerification`, which accepts every proof, so no
/// proof is authenticated in these tests.
contract TestBridge2_processMessageRecipientLocked is TestBridge2Base {
    /// @dev Gas sent with a relay that must complete. The bridge forwards at most 30,000 gas to a
    /// vault's `inNonReentrant()`, so a view that never returns can burn only that much, and the
    /// relay completes on a small part of this amount. The amount is fixed so that a bridge
    /// forwarding more would show: a view given all the gas left would burn it, and the relay
    /// would run out of gas.
    uint256 private constant _RELAY_GAS = 2_000_000;

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    // What the check is for. A relayer relays a message to a token vault from inside that vault.
    // The vault's own lock makes the delivery fail, and the bridge refuses to record the failure
    // or to pay for it. The message stays NEW and a later relay delivers it.
    function test_processMessage_RevertWhen_RelayerReentersFromInsideRegisteredVault() public {
        NonReentrantRecipient vault = _deployRecipient();
        _registerVault("erc20_vault", address(vault));
        ReenteringRelayer relayer = new ReenteringRelayer(eBridge);

        IBridge.Message memory message = _invocationMessage(1, address(vault));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        // The relayer enters the vault and relays from inside it. It catches the revert of
        // `processMessage`, so this transaction succeeds and what follows is not merely the
        // effect of a transaction that was rolled back.
        relayer.relayFromInside(vault, message);

        assertEq(
            relayer.processMessageRevertData(),
            abi.encodeWithSelector(Bridge.B_RECIPIENT_LOCKED.selector)
        );
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(address(relayer).balance, 0);
        assertEq(Alice.balance, ownerBalance);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(vault.invocations(), 0);

        // An ordinary relay, made while the vault is not inside any call, delivers the message.
        uint256 carolBalance = Carol.balance;

        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(vault.invocations(), 1);
        assertGt(Carol.balance, carolBalance);
    }

    // The same relayer and the same contract, but the recipient is not a registered vault. The
    // bridge does not ask it anything, although its lock is held and it would say so. The failure
    // is recorded as it always was, the relayer is paid, and anyone can retry the message.
    function test_processMessage_RecordsRetriableWhenRelayerReentersFromInsideGenericRecipient()
        public
    {
        NonReentrantRecipient recipient = _deployRecipient();
        ReenteringRelayer relayer = new ReenteringRelayer(eBridge);

        IBridge.Message memory message = _invocationMessage(2, address(recipient));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectCall(address(recipient), abi.encodeCall(EssentialContract.inNonReentrant, ()), 0);
        relayer.relayFromInside(recipient, message);

        assertTrue(relayer.processMessageReturned());
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);
        assertEq(recipient.invocations(), 0);

        // The fee left the bridge: the relayer's share went to the relayer, the rest to Alice.
        uint256 relayerFee = address(relayer).balance;
        assertGt(relayerFee, 0);
        assertEq(Alice.balance - ownerBalance, message.fee - relayerFee);
        assertEq(bridgeBalance - address(eBridge).balance, message.fee);

        // The retry is open to anyone: David is neither the message's owner nor its relayer.
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.prank(David);
        eBridge.retryMessage(message, false);

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(recipient.invocations(), 1);
    }

    function test_processMessage_RevertWhen_RelayedInvocationFailsAndERC20VaultIsLocked() public {
        _assertRelayRevertsWhenVaultIsLocked("erc20_vault", 4);
    }

    function test_processMessage_RevertWhen_RelayedInvocationFailsAndERC721VaultIsLocked() public {
        _assertRelayRevertsWhenVaultIsLocked("erc721_vault", 5);
    }

    function test_processMessage_RevertWhen_RelayedInvocationFailsAndERC1155VaultIsLocked() public {
        _assertRelayRevertsWhenVaultIsLocked("erc1155_vault", 6);
    }

    function test_processMessage_RecordsRetriableWhenVaultIsNotLocked() public {
        LockReportingRecipient vault = _deployStandInVault("erc20_vault");
        vault.setShouldRevert(true);

        _assertRelayRecordsRetriable(_invocationMessage(8, address(vault)));
        assertEq(vault.invocations(), 0);
    }

    function test_processMessage_RecordsRetriableWhenOwnerProcessesLockedVault() public {
        LockReportingRecipient vault = _deployStandInVault("erc20_vault");
        vault.setShouldRevert(true);
        vault.setLocked(true);

        IBridge.Message memory message = _invocationMessage(9, address(vault));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        // The owner's path does not ask the vault for its lock at all.
        vm.expectCall(address(vault), abi.encodeCall(EssentialContract.inNonReentrant, ()), 0);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RETRIABLE);
        vm.prank(Alice);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.RETRIABLE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_FAILED);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);
        // No relayer took part, so the owner gets the whole fee back.
        assertEq(Alice.balance - ownerBalance, message.fee);
        assertEq(bridgeBalance - address(eBridge).balance, message.fee);
    }

    function test_processMessage_IgnoresVaultLockWhenInvocationSucceeds() public {
        LockReportingRecipient vault = _deployStandInVault("erc20_vault");
        vault.setLocked(true);

        IBridge.Message memory message = _invocationMessage(10, address(vault));
        bytes32 hash = eBridge.hashMessage(message);
        uint256 relayerBalance = Carol.balance;

        // The lock is only asked for after a failed invocation.
        vm.expectCall(address(vault), abi.encodeCall(EssentialContract.inNonReentrant, ()), 0);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.DONE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.DONE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_OK);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.DONE);
        assertEq(vault.invocations(), 1);
        assertGt(Carol.balance, relayerBalance);
    }

    function test_processMessage_RecordsRetriableWhenVaultLockViewReturnsNonBool() public {
        address vault = address(new RejectingRecipient_NonBoolLockView());
        _registerVault("erc20_vault", vault);

        _assertRelayRecordsRetriable(_invocationMessage(12, vault));
    }

    function test_processMessage_RecordsRetriableWhenVaultLockViewRunsOutOfGas() public {
        address vault = address(new RejectingRecipient_SpinningLockView());
        _registerVault("erc20_vault", vault);

        _assertRelayRecordsRetriable(_invocationMessage(13, vault));
    }

    function test_processMessage_RecordsRetriableWhenVaultLockViewRevertsWithTrue() public {
        address vault = address(new RejectingRecipient_LockViewRevertingWithTrue());
        _registerVault("erc20_vault", vault);

        _assertRelayRecordsRetriable(_invocationMessage(14, vault));
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev An L2 -> L1 message owned by Alice that invokes `_to` on Ethereum. It carries a fee
    /// and a gas limit, so a relayer may process it, and no value.
    /// @param _id The message id.
    /// @param _to The recipient to invoke.
    /// @return message_ The message.
    function _invocationMessage(
        uint64 _id,
        address _to
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_.id = _id;
        message_.srcChainId = taikoChainId;
        message_.destChainId = ethereumChainId;
        message_.srcOwner = Alice;
        message_.destOwner = Alice;
        message_.to = _to;
        message_.value = 0;
        message_.fee = 0.001 ether;
        message_.gasLimit = 1_000_000;
        message_.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, (""));
    }

    /// @dev Makes `_vault` one of the token vaults of the chain `eBridge` runs on, by registering
    /// it in the bridge's resolver under `_name`.
    /// @param _name One of `erc20_vault`, `erc721_vault` and `erc1155_vault`.
    /// @param _vault The address to register.
    function _registerVault(bytes32 _name, address _vault) private {
        // `register` writes for the current chain, which must be the one the messages are
        // processed on. Only the resolver's owner may register.
        assertEq(block.chainid, ethereumChainId);
        vm.prank(deployer);
        register(_name, _vault);
        assertEq(resolver.resolve(ethereumChainId, _name, false), _vault);
    }

    /// @dev Deploys a stand-in and registers it as a vault.
    /// @param _name The vault name to register it under.
    /// @return vault_ The stand-in, which accepts invocations and reports no lock until told to.
    function _deployStandInVault(bytes32 _name) private returns (LockReportingRecipient vault_) {
        vault_ = new LockReportingRecipient();
        _registerVault(_name, address(vault_));
    }

    /// @dev Deploys a `NonReentrantRecipient` behind an ERC-1967 proxy, with the helper the tests
    /// deploy the vaults with. It is not registered.
    /// @return recipient_ The proxied recipient.
    function _deployRecipient() private returns (NonReentrantRecipient recipient_) {
        recipient_ = NonReentrantRecipient(
            deploy({
                name: "",
                impl: address(new NonReentrantRecipient()),
                data: abi.encodeCall(NonReentrantRecipient.init, (address(0)))
            })
        );
    }

    /// @dev A stand-in registered under `_name` rejects the invocation and reports a held lock.
    /// Carol's relay must revert: nothing is recorded and nobody is paid.
    /// @param _name The vault name to register the stand-in under.
    /// @param _id The message id.
    function _assertRelayRevertsWhenVaultIsLocked(bytes32 _name, uint64 _id) private {
        LockReportingRecipient vault = _deployStandInVault(_name);
        vault.setShouldRevert(true);
        vault.setLocked(true);

        IBridge.Message memory message = _invocationMessage(_id, address(vault));
        uint256 relayerBalance = Carol.balance;
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        vm.prank(Carol);
        vm.expectRevert(Bridge.B_RECIPIENT_LOCKED.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.NEW);
        assertEq(Carol.balance, relayerBalance);
        assertEq(Alice.balance, ownerBalance);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(vault.invocations(), 0);
    }

    /// @dev Carol relays `_message`, whose recipient rejects the invocation. The message must become
    /// RETRIABLE, with Carol paid from the fee and Alice refunded the rest.
    /// @param _message The message to relay.
    function _assertRelayRecordsRetriable(IBridge.Message memory _message) private {
        bytes32 hash = eBridge.hashMessage(_message);
        uint256 relayerBalance = Carol.balance;
        uint256 ownerBalance = Alice.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectCall(_message.to, abi.encodeCall(EssentialContract.inNonReentrant, ()), 1);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(hash, IBridge.Status.RETRIABLE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage{ gas: _RELAY_GAS }(_message, FAKE_PROOF);

        assertTrue(status == IBridge.Status.RETRIABLE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_FAILED);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RETRIABLE);

        uint256 relayerFee = Carol.balance - relayerBalance;
        assertGt(relayerFee, 0);
        assertEq(Alice.balance - ownerBalance, _message.fee - relayerFee);
        assertEq(bridgeBalance - address(eBridge).balance, _message.fee);
    }
}
