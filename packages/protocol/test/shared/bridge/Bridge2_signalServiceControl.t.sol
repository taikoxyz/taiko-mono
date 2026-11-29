// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2Base } from "./TestBridge2Base.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { RLPWriter } from "@optimism/packages/contracts-bedrock/src/libraries/rlp/RLPWriter.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { console2 } from "forge-std/src/console2.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { ForkRouter } from "src/shared/fork-router/ForkRouter.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @dev A recipient that rejects every Ether transfer, so a delivery to it fails.
contract RecipientRejectingEther {
    /// @notice Rejects every Ether transfer.
    receive() external payable {
        revert("rejected");
    }
}

/// @dev A signal service whose `verifySignalReceived` never reverts: it vouches for every signal,
/// one from the zero address included. Everything else is the real `SignalService`.
contract SignalService_AcceptingEverything is SignalService {
    /// @notice Creates the signal service.
    /// @dev The parameters are not named after the base contract's `_authorizedSyncer` and
    /// `_remoteSignalService` immutables, which they would shadow.
    /// @param _syncer Address that can save checkpoints to this contract.
    /// @param _remote Address of the remote signal service.
    constructor(address _syncer, address _remote) SignalService(_syncer, _remote, address(0)) { }

    /// @inheritdoc ISignalService
    function verifySignalReceived(
        uint64, /*_chainId*/
        address, /*_app*/
        bytes32, /*_signal*/
        bytes calldata /*_proof*/
    )
        external
        pure
        override
    { }
}

/// @dev The real `ForkRouter` with the one decision it leaves to its subclasses filled in: calls
/// to a single selector go to the old fork, everything else goes to the new fork.
contract ForkRouter_RoutingOneSelectorToOldFork is ForkRouter {
    bytes4 private immutable _oldForkSelector;

    /// @notice Creates the router.
    /// @param _oldFork The fork that serves `_selector`.
    /// @param _newFork The fork that serves every other call.
    /// @param _selector The selector routed to the old fork.
    constructor(
        address _oldFork,
        address _newFork,
        bytes4 _selector
    )
        ForkRouter(_oldFork, _newFork)
    {
        _oldForkSelector = _selector;
    }

    /// @inheritdoc ForkRouter
    function shouldRouteToOldFork(bytes4 _selector) public view override returns (bool) {
        return _selector == _oldForkSelector;
    }
}

/// @dev `verifySignalReceived` returns nothing, so a call that executes no code looks the same as
/// a successful verification. The bridge therefore follows every verification that passes with a
/// control: the same signal, claimed to come from the zero address, without a proof. A signal
/// service that verifies rejects it, and one that accepts it is not trusted with the first answer
/// either. These tests pin that control: what it stops, that it is all the bridge adds to a claim
/// or a recall, that it lets nothing through the real verification rejects, and what it costs.
/// @dev The fixture is the one of `Bridge2_signalCacheMerkleProof.t.sol`: two real bridges and two
/// UNMODIFIED `SignalService` contracts behind their proxies, attesting to each other's storage
/// through real merkle proofs. A broken signal service is one of these proxies, repointed. The
/// proof builder is copied from that file, which documents how the single-leaf tries come about.
/// @dev Messages go from Ethereum to Taiko: `processMessage` runs on the Taiko bridge against the
/// message signal sent on Ethereum, `recallMessage` on the Ethereum bridge against the failure
/// signal sent on Taiko.
contract TestBridge2_signalServiceControl is TestBridge2Base {
    uint256 private constant VALUE = 1 ether;

    /// @dev No proof at all, which a signal service accepts only for a cached signal.
    bytes private constant EMPTY_PROOF = "";

    /// @dev EIP-1967 implementation slot.
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev A loose ceiling on what the control call may cost, far above what it does cost. It is
    /// there to catch a control that starts doing real work, not to pin a number.
    uint256 private constant MAX_CONTROL_CALL_GAS = 5000;

    SignalService private tSignalService;
    Bridge private taikoBridge;
    RecipientRejectingEther private rejectingRecipient;

    /// @dev An address without code, for a proxy, a fork router or a bridge to point at.
    address private noCode;

    /// @dev The remote block the next checkpoint is saved for.
    uint48 private nextCheckpointBlock = 100;

    /// @dev Deploys the Taiko bridge and points two unmodified signal services at each other.
    function setUpOnTaiko() internal override {
        // Both signal services are the unmodified contract. Each attests to the storage of the
        // other, and takes its checkpoints from this test in place of the inbox or the anchor.
        tSignalService = deploySignalService(address(this), address(eSignalService), deployer);
        eSignalService.upgradeTo(
            address(new SignalService(address(this), address(tSignalService), address(0)))
        );

        taikoBridge = deployBridge(
            address(
                new Bridge(
                    address(resolver),
                    address(tSignalService),
                    address(0),
                    address(0),
                    true,
                    type(uint64).max,
                    type(uint64).max
                )
            )
        );
        vm.deal(address(taikoBridge), 10_000 ether);

        rejectingRecipient = new RecipientRejectingEther();
        noCode = makeAddr("no code");
    }

    // ---------------------------------------------------------------
    // Signal service that executes no code
    // ---------------------------------------------------------------

    /// @notice A proxy whose implementation has no code answers every call with success and no
    /// data. Against such a signal service the bridge delivers nothing, and the message is
    /// delivered once the signal service verifies again.
    function test_processMessage_RevertWhen_SignalServiceImplementationHasNoCode() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        address implementation = _implementationOf(tSignalService);

        _pointAtAddressWithoutCode(tSignalService);
        _assertNothingProcessable(sent, proof);

        _setImplementation(tSignalService, implementation);
        _assertOnlyGenuineMessageProcessable(sent, proof);
    }

    /// @notice Against the same signal service a recall does not get as far as the signal check:
    /// `isSignalSent` returns no data for the bridge to decode, so the recall reverts there, with
    /// no reason of the bridge's own. `isMessageFailed` only makes the signal check, and reports
    /// false.
    function test_recallMessage_RevertWhen_SignalServiceImplementationHasNoCode() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        uint256 bridgeBalance = address(eBridge).balance;

        _pointAtAddressWithoutCode(eSignalService);
        _assertVouchesForFailureNeverReported(hash);

        vm.prank(Carol);
        (bool success, bytes memory returnData) =
            address(eBridge).call(abi.encodeCall(IBridge.recallMessage, (sent, EMPTY_PROOF)));
        _assertRevertedOutsideSignalCheck(success, returnData);

        assertFalse(eBridge.isMessageFailed(sent, EMPTY_PROOF), "failure never reported");
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(Bob.balance, 0);
    }

    /// @notice The production topology, proxy -> fork router -> fork, with the fork that serves
    /// `verifySignalReceived` at an address without code. The router's constructor does not check
    /// its forks for code and the proxy's upgrade check passes, so this state is one upgrade away.
    /// The bridge delivers nothing against it.
    function test_processMessage_RevertWhen_ForkRouterRoutesVerificationToForkWithoutCode() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        address implementation = _implementationOf(tSignalService);

        _routeVerificationToForkWithoutCode(tSignalService);
        _assertNothingProcessable(sent, proof);

        // The router is upgradeable by the same owner, which repairs the signal service.
        vm.prank(deployer);
        tSignalService.upgradeTo(implementation);
        _assertOnlyGenuineMessageProcessable(sent, proof);
    }

    /// @notice Behind the same router `isSignalSent` still runs the real signal service, so a
    /// recall reaches the signal check, and stops there: Bob does not get a message refunded that
    /// did not fail on Taiko.
    function test_recallMessage_RevertWhen_ForkRouterRoutesVerificationToForkWithoutCode() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);

        _routeVerificationToForkWithoutCode(eSignalService);
        assertTrue(eSignalService.isSignalSent(address(eBridge), hash));

        _assertNotRecallable(sent, hash);
    }

    // ---------------------------------------------------------------
    // Signal service that accepts everything
    // ---------------------------------------------------------------

    /// @notice A signal service that does run code but never rejects a signal fails the control
    /// just the same, and the bridge delivers nothing against it.
    function test_processMessage_RevertWhen_SignalServiceAcceptsEverything() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        address implementation = _implementationOf(tSignalService);

        _upgradeToAcceptingEverything(tSignalService, address(eSignalService));
        _assertNothingProcessable(sent, proof);

        vm.prank(deployer);
        tSignalService.upgradeTo(implementation);
        _assertOnlyGenuineMessageProcessable(sent, proof);
    }

    /// @notice Nor does the bridge refund anything against a signal service that never rejects.
    function test_recallMessage_RevertWhen_SignalServiceAcceptsEverything() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);

        _upgradeToAcceptingEverything(eSignalService, address(tSignalService));

        _assertNotRecallable(sent, hash);
    }

    // ---------------------------------------------------------------
    // Signal service address without code
    // ---------------------------------------------------------------

    /// @notice A bridge whose signal service address has no code at all, proxy included, never
    /// gets to the control, nor to the verification before it: Solidity checks the callee for code
    /// before a call that returns nothing, and reverts outside the bridge's `try` when there is
    /// none. So `processMessage` reverts, though not with `B_SIGNAL_NOT_RECEIVED`, and
    /// `isMessageReceived` reverts as well instead of returning false.
    function test_processMessage_RevertWhen_SignalServiceAddressHasNoCode() public {
        Bridge bridge = _deployBridgeOnSignalServiceWithoutCode();
        IBridge.Message memory forged = _forgedMessage();
        vm.chainId(taikoChainId);

        vm.expectCall(
            noCode, abi.encodeWithSelector(ISignalService.verifySignalReceived.selector), 0
        );

        vm.prank(Emma);
        (bool success, bytes memory returnData) =
            address(bridge).call(abi.encodeCall(IBridge.processMessage, (forged, EMPTY_PROOF)));
        _assertRevertedOutsideSignalCheck(success, returnData);

        (success, returnData) = address(bridge)
            .staticcall(abi.encodeCall(Bridge.isMessageReceived, (forged, EMPTY_PROOF)));
        _assertRevertedOutsideSignalCheck(success, returnData);

        assertTrue(bridge.messageStatus(bridge.hashMessage(forged)) == IBridge.Status.NEW);
        assertEq(address(bridge).balance, 10 ether);
        assertEq(Emma.balance, 0);
    }

    /// @notice The same bridge refunds nothing either. A recall reverts where it asks whether the
    /// message was sent, which returns no data to decode, and `isMessageFailed` reverts on the
    /// code check like `isMessageReceived` does.
    function test_recallMessage_RevertWhen_SignalServiceAddressHasNoCode() public {
        Bridge bridge = _deployBridgeOnSignalServiceWithoutCode();
        IBridge.Message memory forged = _forgedMessage();

        vm.expectCall(
            noCode, abi.encodeWithSelector(ISignalService.verifySignalReceived.selector), 0
        );

        vm.prank(Emma);
        (bool success, bytes memory returnData) =
            address(bridge).call(abi.encodeCall(IBridge.recallMessage, (forged, EMPTY_PROOF)));
        _assertRevertedOutsideSignalCheck(success, returnData);

        (success, returnData) = address(bridge)
            .staticcall(abi.encodeCall(Bridge.isMessageFailed, (forged, EMPTY_PROOF)));
        _assertRevertedOutsideSignalCheck(success, returnData);

        assertTrue(bridge.messageStatus(bridge.hashMessage(forged)) == IBridge.Status.NEW);
        assertEq(address(bridge).balance, 10 ether);
        assertEq(Emma.balance, 0);
    }

    // ---------------------------------------------------------------
    // Normal path
    // ---------------------------------------------------------------

    /// @notice A claim asks the signal service exactly twice: first to verify the message signal
    /// with the proof, then the control. The signal service passes the first and rejects the
    /// second, and neither writes it.
    function test_processMessage_VerifiesSignalThenRunsControl() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        vm.chainId(taikoChainId);

        vm.startStateDiffRecording();
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, proof);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        _assertVerifiedThenControlled({
            _accesses: accesses,
            _signalService: tSignalService,
            _bridge: address(taikoBridge),
            _verification: abi.encodeCall(
                ISignalService.verifySignalReceived,
                (ethereumChainId, address(eBridge), hash, proof)
            ),
            _control: abi.encodeCall(
                ISignalService.verifySignalReceived,
                (ethereumChainId, address(0), hash, EMPTY_PROOF)
            )
        });
        assertTrue(status == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice A recall asks the signal service exactly twice as well: first to verify the failure
    /// signal with the proof, then the control, again without a write.
    function test_recallMessage_VerifiesSignalThenRunsControl() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        bytes32 failureSignal = eBridge.signalForFailedMessage(hash);
        bytes memory proof = _checkpointAndProveFailureSignal(hash);

        vm.startStateDiffRecording();
        vm.prank(Carol);
        eBridge.recallMessage(sent, proof);
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        _assertVerifiedThenControlled({
            _accesses: accesses,
            _signalService: eSignalService,
            _bridge: address(eBridge),
            _verification: abi.encodeCall(
                ISignalService.verifySignalReceived,
                (taikoChainId, address(taikoBridge), failureSignal, proof)
            ),
            _control: abi.encodeCall(
                ISignalService.verifySignalReceived,
                (taikoChainId, address(0), failureSignal, EMPTY_PROOF)
            )
        });
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
    }

    // ---------------------------------------------------------------
    // The control does not stand in for the verification
    // ---------------------------------------------------------------

    /// @notice A signal service that rejects the control has only shown that it verifies. What it
    /// verified still has to pass: bytes that are no proof, the proof of another message, no proof
    /// for a signal that is not cached, and any proof while the signal service is paused are all
    /// rejected, and cost the message nothing.
    function test_processMessage_RevertWhen_ProofInvalidOrMissingOrSignalServicePaused() public {
        (IBridge.Message memory sent, bytes32 hash) = _send(Zachary);
        (, bytes32 otherHash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        bytes memory otherProof = _checkpointAndProveMessageSignal(otherHash);
        uint256 bridgeBalance = address(taikoBridge).balance;
        vm.chainId(taikoChainId);

        _expectProcessRevert(sent, hex"01");
        _expectProcessRevert(sent, otherProof);
        _expectProcessRevert(sent, EMPTY_PROOF);

        vm.prank(deployer);
        tSignalService.pause();
        _expectProcessRevert(sent, proof);
        vm.prank(deployer);
        tSignalService.unpause();

        assertTrue(taikoBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(address(taikoBridge).balance, bridgeBalance);
        assertEq(Zachary.balance, 0);

        assertTrue(taikoBridge.isMessageReceived(sent, proof));
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent, proof);
        assertTrue(status == IBridge.Status.DONE);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice The same for a recall: none of these gets a message refunded, and its genuine
    /// failure proof still does.
    function test_recallMessage_RevertWhen_ProofInvalidOrMissingOrSignalServicePaused() public {
        (IBridge.Message memory sent, bytes32 hash) = _sendAndFailOnTaiko();
        (, bytes32 otherHash) = _sendAndFailOnTaiko();
        bytes memory proof = _checkpointAndProveFailureSignal(hash);
        bytes memory otherProof = _checkpointAndProveFailureSignal(otherHash);
        uint256 bridgeBalance = address(eBridge).balance;

        _expectRecallRevert(sent, hex"01");
        _expectRecallRevert(sent, otherProof);
        _expectRecallRevert(sent, EMPTY_PROOF);

        vm.prank(deployer);
        eSignalService.pause();
        _expectRecallRevert(sent, proof);
        vm.prank(deployer);
        eSignalService.unpause();

        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.NEW);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(Bob.balance, 0);

        assertTrue(eBridge.isMessageFailed(sent, proof));
        vm.prank(Carol);
        eBridge.recallMessage(sent, proof);
        assertTrue(eBridge.messageStatus(hash) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, VALUE);
    }

    // ---------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------

    /// @notice What the control adds to a claim: one more call to the signal service, which by
    /// then is warm, and which the unmodified `SignalService` rejects on its first check. The call
    /// is issued here the way the bridge issues it, right after the verification it follows, and
    /// held to a loose ceiling.
    /// @dev Runs in one transaction, so the verification leaves the signal service warm for the
    /// control, as it does in the bridge.
    /// forge-config: default.isolate = false
    function test_processMessage_ControlCallGasStaysBelowCeiling() public {
        (, bytes32 hash) = _send(Zachary);
        bytes memory proof = _checkpointAndProveMessageSignal(hash);
        vm.chainId(taikoChainId);

        tSignalService.verifySignalReceived(ethereumChainId, address(eBridge), hash, proof);

        bool rejected;
        uint256 gasBefore = gasleft();
        try tSignalService.verifySignalReceived(ethereumChainId, address(0), hash, EMPTY_PROOF) { }
        catch {
            rejected = true;
        }
        uint256 controlGas = gasBefore - gasleft();

        // The call itself, and the same with what this contract spends on issuing and catching it.
        console2.log("control call gas, callee:", vm.lastCallGas().gasTotalUsed);
        console2.log("control call gas, caller:", controlGas);
        assertTrue(rejected, "the signal service accepted the control");
        assertLt(controlGas, MAX_CONTROL_CALL_GAS);
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Bob sends 1 ether from Ethereum to `_to` on Taiko, leaving him with no Ether. The
    /// message carries a gas limit, so a relayer may process it as well, but no fee.
    function _send(address _to) private returns (IBridge.Message memory sent_, bytes32 hash_) {
        IBridge.Message memory message = _l1ToL2Message(Bob, VALUE);
        message.to = _to;
        message.gasLimit = 1_000_000;

        vm.deal(Bob, VALUE);
        vm.prank(Bob);
        (hash_, sent_) = eBridge.sendMessage{ value: VALUE }(message);
    }

    /// @dev Bob's message fails on Taiko for good: its recipient rejects it and Bob gives up on it,
    /// which makes the Taiko bridge send the failure signal a recall on Ethereum has to verify.
    function _sendAndFailOnTaiko() private returns (IBridge.Message memory sent_, bytes32 hash_) {
        (sent_, hash_) = _send(address(rejectingRecipient));
        bytes memory proof = _checkpointAndProveMessageSignal(hash_);

        vm.chainId(taikoChainId);
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(sent_, proof);
        assertTrue(status == IBridge.Status.RETRIABLE);
        vm.prank(Bob);
        taikoBridge.failMessage(sent_);
        vm.chainId(ethereumChainId);
    }

    /// @dev A message for the Taiko bridge that nobody sent on Ethereum, paying 1,000 ether of the
    /// bridge's Ether to Emma, who as its owner needs no relayer.
    function _forgedMessage() private view returns (IBridge.Message memory message_) {
        message_ = _l1ToL2Message(Emma, 1000 ether);
        message_.from = Emma;
        message_.to = Emma;
    }

    /// @dev Points the proxy of `_signalService` at an address without code. The proxy's own
    /// upgrade refuses such a target, so the slot is written directly, the way a genesis
    /// allocation naming a wrong address would leave it.
    function _pointAtAddressWithoutCode(SignalService _signalService) private {
        assertEq(noCode.code.length, 0);
        _setImplementation(_signalService, noCode);
    }

    /// @dev Upgrades the proxy of `_signalService` to a fork router that sends
    /// `verifySignalReceived` to an address without code and every other call to the
    /// implementation the proxy ran until now.
    function _routeVerificationToForkWithoutCode(SignalService _signalService) private {
        assertEq(noCode.code.length, 0);
        address router = address(
            new ForkRouter_RoutingOneSelectorToOldFork({
                _oldFork: noCode,
                _newFork: _implementationOf(_signalService),
                _selector: ISignalService.verifySignalReceived.selector
            })
        );
        vm.prank(deployer);
        _signalService.upgradeTo(router);
    }

    /// @dev Upgrades the proxy of `_signalService` to an implementation that accepts every signal.
    function _upgradeToAcceptingEverything(
        SignalService _signalService,
        address _remote
    )
        private
    {
        address implementation =
            address(new SignalService_AcceptingEverything(address(this), _remote));
        vm.prank(deployer);
        _signalService.upgradeTo(implementation);
    }

    /// @dev Deploys a funded bridge on Taiko, behind a proxy, whose signal service is an address
    /// without code.
    function _deployBridgeOnSignalServiceWithoutCode() private returns (Bridge bridge_) {
        assertEq(noCode.code.length, 0);
        address implementation = address(
            new Bridge(
                address(resolver),
                noCode,
                address(0),
                address(0),
                true,
                type(uint64).max,
                type(uint64).max
            )
        );
        bridge_ = Bridge(
            payable(new ERC1967Proxy(implementation, abi.encodeCall(Bridge.init, (address(0)))))
        );
        vm.deal(address(bridge_), 10 ether);
    }

    /// @dev Asserts that the Taiko bridge delivers nothing while its signal service vouches for
    /// everything: neither a message nobody sent nor the genuine `_sent` with its valid `_proof`,
    /// and none of its Ether moves.
    function _assertNothingProcessable(
        IBridge.Message memory _sent,
        bytes memory _proof
    )
        private
    {
        IBridge.Message memory forged = _forgedMessage();
        bytes32 forgedHash = taikoBridge.hashMessage(forged);
        uint256 bridgeBalance = address(taikoBridge).balance;
        vm.chainId(taikoChainId);

        // What the control is for: asked directly, the signal service vouches for a message that
        // was never sent, and for one sent from the zero address.
        tSignalService.verifySignalReceived(
            ethereumChainId, address(eBridge), forgedHash, EMPTY_PROOF
        );
        tSignalService.verifySignalReceived(ethereumChainId, address(0), forgedHash, EMPTY_PROOF);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Emma);
        taikoBridge.processMessage(forged, EMPTY_PROOF);
        assertFalse(taikoBridge.isMessageReceived(forged, EMPTY_PROOF), "message never sent");

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(_sent, _proof);
        assertFalse(taikoBridge.isMessageReceived(_sent, _proof), "signal service not verifying");

        assertTrue(taikoBridge.messageStatus(forgedHash) == IBridge.Status.NEW);
        assertTrue(taikoBridge.messageStatus(taikoBridge.hashMessage(_sent)) == IBridge.Status.NEW);
        assertEq(address(taikoBridge).balance, bridgeBalance);
        assertEq(Emma.balance, 0);
        assertEq(_sent.to.balance, 0);
        vm.chainId(ethereumChainId);
    }

    /// @dev Asserts that the Taiko bridge tells messages apart again: it delivers the genuine
    /// `_sent` with its valid `_proof` and still not a message nobody sent.
    function _assertOnlyGenuineMessageProcessable(
        IBridge.Message memory _sent,
        bytes memory _proof
    )
        private
    {
        IBridge.Message memory forged = _forgedMessage();
        vm.chainId(taikoChainId);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Emma);
        taikoBridge.processMessage(forged, EMPTY_PROOF);
        assertEq(Emma.balance, 0);

        assertTrue(taikoBridge.isMessageReceived(_sent, _proof));
        vm.prank(Carol);
        (IBridge.Status status,) = taikoBridge.processMessage(_sent, _proof);
        assertTrue(status == IBridge.Status.DONE);
        assertEq(_sent.to.balance, _sent.value);
        vm.chainId(ethereumChainId);
    }

    /// @dev Asserts that the Ethereum signal service, asked directly, vouches for a failure of the
    /// message `_hash` that the Taiko bridge never reported.
    function _assertVouchesForFailureNeverReported(bytes32 _hash) private view {
        eSignalService.verifySignalReceived(
            taikoChainId, address(taikoBridge), eBridge.signalForFailedMessage(_hash), EMPTY_PROOF
        );
    }

    /// @dev Asserts that the Ethereum bridge does not refund `_sent`, which did not fail on Taiko,
    /// while its signal service vouches for everything, and that none of its Ether moves.
    function _assertNotRecallable(IBridge.Message memory _sent, bytes32 _hash) private {
        uint256 bridgeBalance = address(eBridge).balance;
        _assertVouchesForFailureNeverReported(_hash);

        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        eBridge.recallMessage(_sent, EMPTY_PROOF);
        assertFalse(eBridge.isMessageFailed(_sent, EMPTY_PROOF), "failure never reported");

        assertTrue(eBridge.messageStatus(_hash) == IBridge.Status.NEW);
        assertEq(address(eBridge).balance, bridgeBalance);
        assertEq(Bob.balance, 0);
    }

    /// @dev Asserts that a call to a bridge reverted, and not from the signal check. The revert
    /// data is compared no further: where the bridge reverts without a reason, forge puts one of
    /// its own in that place from `-vvv` on ("call to non-contract address").
    function _assertRevertedOutsideSignalCheck(
        bool _success,
        bytes memory _returnData
    )
        private
        pure
    {
        assertFalse(_success, "the call went through");
        assertTrue(
            bytes4(_returnData) != Bridge.B_SIGNAL_NOT_RECEIVED.selector,
            "reverted from the signal check"
        );
    }

    /// @dev Expects `processMessage` on the Taiko bridge, called by a relayer on Taiko, to reject
    /// `_proof` for `_sent`, and `isMessageReceived` to agree.
    function _expectProcessRevert(
        IBridge.Message memory _sent,
        bytes memory _proof
    )
        private
    {
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        taikoBridge.processMessage(_sent, _proof);
        assertFalse(taikoBridge.isMessageReceived(_sent, _proof));
    }

    /// @dev Expects `recallMessage` on the Ethereum bridge to reject `_proof` for `_sent`, and
    /// `isMessageFailed` to agree.
    function _expectRecallRevert(
        IBridge.Message memory _sent,
        bytes memory _proof
    )
        private
    {
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        vm.prank(Carol);
        eBridge.recallMessage(_sent, _proof);
        assertFalse(eBridge.isMessageFailed(_sent, _proof));
    }

    /// @dev Asserts what a state diff recorded of one claim or recall: `_bridge` asked
    /// `_signalService` to verify exactly twice, first `_verification`, which passed, then
    /// `_control`, which was rejected. It never asked it to cache a signal, and the signal service
    /// was read but not written.
    function _assertVerifiedThenControlled(
        VmSafe.AccountAccess[] memory _accesses,
        SignalService _signalService,
        address _bridge,
        bytes memory _verification,
        bytes memory _control
    )
        private
        pure
    {
        uint256 verifications;
        uint256 reads;
        for (uint256 i; i < _accesses.length; ++i) {
            VmSafe.AccountAccess memory access = _accesses[i];

            // Storage is recorded under the account it belongs to, so the reads the implementation
            // makes on behalf of the proxy count here.
            for (uint256 j; j < access.storageAccesses.length; ++j) {
                if (access.storageAccesses[j].account != address(_signalService)) continue;
                assertFalse(access.storageAccesses[j].isWrite, "signal service storage written");
                ++reads;
            }

            if (access.account != address(_signalService)) continue;
            if (
                access.kind != VmSafe.AccountAccessKind.Call
                    && access.kind != VmSafe.AccountAccessKind.StaticCall
            ) continue;

            bytes4 selector = bytes4(access.data);
            assertTrue(
                selector != ISignalService.proveSignalReceived.selector,
                "the bridge asked the signal service to cache the signal"
            );
            if (selector != ISignalService.verifySignalReceived.selector) continue;

            assertEq(access.accessor, _bridge, "not the bridge verifying");
            assertTrue(access.kind == VmSafe.AccountAccessKind.StaticCall, "verification may write");
            if (verifications == 0) {
                assertEq(access.data, _verification, "first call is not the verification");
                assertFalse(access.reverted, "the verification was rejected");
            } else {
                assertEq(access.data, _control, "second call is not the control");
                assertTrue(access.reverted, "the control was accepted");
            }
            ++verifications;
        }

        assertEq(verifications, 2, "calls to verifySignalReceived");
        assertGt(reads, 0, "signal service was not consulted");
    }

    /// @dev The implementation the proxy of `_signalService` delegates to.
    function _implementationOf(SignalService _signalService) private view returns (address) {
        return address(uint160(uint256(vm.load(address(_signalService), IMPLEMENTATION_SLOT))));
    }

    /// @dev Makes the proxy of `_signalService` delegate to `_implementation`, with no check.
    function _setImplementation(
        SignalService _signalService,
        address _implementation
    )
        private
    {
        vm.store(
            address(_signalService), IMPLEMENTATION_SLOT, bytes32(uint256(uint160(_implementation)))
        );
    }

    /// @dev The slot in which the Ethereum signal service holds the signal of a message sent by
    /// the Ethereum bridge.
    function _messageSignalSlot(bytes32 _hash) private view returns (bytes32) {
        return eSignalService.getSignalSlot(ethereumChainId, address(eBridge), _hash);
    }

    /// @dev Checkpoints Ethereum on the Taiko signal service and returns the proof that the
    /// Ethereum bridge sent the message.
    function _checkpointAndProveMessageSignal(bytes32 _hash) private returns (bytes memory proof_) {
        ICheckpointStore.Checkpoint memory checkpoint;
        (checkpoint, proof_) = _prove(eSignalService, _messageSignalSlot(_hash));
        tSignalService.saveCheckpoint(checkpoint);
    }

    /// @dev Checkpoints Taiko on the Ethereum signal service and returns the proof that the Taiko
    /// bridge sent the failure signal of the message.
    function _checkpointAndProveFailureSignal(bytes32 _hash) private returns (bytes memory proof_) {
        bytes32 slot = tSignalService.getSignalSlot(
            taikoChainId, address(taikoBridge), eBridge.signalForFailedMessage(_hash)
        );
        ICheckpointStore.Checkpoint memory checkpoint;
        (checkpoint, proof_) = _prove(tSignalService, slot);
        eSignalService.saveCheckpoint(checkpoint);
    }

    /// @dev Builds the merkle proof that `_remote` holds its current value in `_slot`, and the
    /// checkpoint to verify it against: the root of a state trie whose only account is `_remote`,
    /// which in turn has `_slot` as the only entry of its storage trie.
    function _prove(
        SignalService _remote,
        bytes32 _slot
    )
        private
        returns (ICheckpointStore.Checkpoint memory checkpoint_, bytes memory proof_)
    {
        address account = address(_remote);

        // Storage trie: keccak256(slot) => rlp(value).
        (bytes32 storageRoot, bytes memory storageLeaf) = _singleLeafTrie(
            keccak256(abi.encodePacked(_slot)),
            RLPWriter.writeUint(uint256(vm.load(account, _slot)))
        );

        // State trie: keccak256(address) => rlp([nonce, balance, storageRoot, codeHash]).
        bytes[] memory fields = new bytes[](4);
        fields[0] = RLPWriter.writeUint(vm.getNonce(account));
        fields[1] = RLPWriter.writeUint(account.balance);
        fields[2] = RLPWriter.writeBytes(abi.encodePacked(storageRoot));
        fields[3] = RLPWriter.writeBytes(abi.encodePacked(account.codehash));
        (bytes32 stateRoot, bytes memory accountLeaf) =
            _singleLeafTrie(keccak256(abi.encodePacked(account)), RLPWriter.writeList(fields));

        checkpoint_ = ICheckpointStore.Checkpoint({
            blockNumber: nextCheckpointBlock++,
            blockHash: keccak256(abi.encode("block", stateRoot)),
            stateRoot: stateRoot
        });

        // `chainId` and `cacheOption` are not read by the signal service and stay zero.
        ISignalService.HopProof[] memory hops = new ISignalService.HopProof[](1);
        hops[0].blockId = checkpoint_.blockNumber;
        hops[0].rootHash = stateRoot;
        hops[0].accountProof = new bytes[](1);
        hops[0].accountProof[0] = accountLeaf;
        hops[0].storageProof = new bytes[](1);
        hops[0].storageProof[0] = storageLeaf;
        proof_ = abi.encode(hops);
    }

    /// @dev A secure trie holding a single entry is one leaf node, which is also its root: the RLP
    /// list of the entry's hex-prefix encoded path and its value. The path is the whole hashed
    /// key, 64 nibbles, so its prefix byte is 0x20: a leaf with an even number of nibbles.
    /// @param _hashedKey The keccak256 hash of the entry's key.
    /// @param _value The entry's value, RLP encoded.
    /// @return root_ The root hash of the trie.
    /// @return leaf_ The trie's only node, which is the whole proof of the entry.
    function _singleLeafTrie(
        bytes32 _hashedKey,
        bytes memory _value
    )
        private
        pure
        returns (bytes32 root_, bytes memory leaf_)
    {
        bytes[] memory node = new bytes[](2);
        node[0] = RLPWriter.writeBytes(abi.encodePacked(hex"20", _hashedKey));
        node[1] = RLPWriter.writeBytes(_value);
        leaf_ = RLPWriter.writeList(node);
        root_ = keccak256(leaf_);
    }
}
