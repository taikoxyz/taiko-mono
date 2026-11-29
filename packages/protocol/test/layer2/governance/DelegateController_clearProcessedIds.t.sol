// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Vm } from "forge-std/src/Vm.sol";
import { DelegateController } from "src/layer2/governance/DelegateController.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import { Layer2Test } from "test/layer2/Layer2Test.sol";

/// @title TestDelegateController_clearProcessedIds
/// @notice `Bridge.clearProcessedIds` on a chain where the bridge's owner acts through the bridge
/// itself, as on Taiko: the owner is the real `DelegateController`, which executes what the DAO
/// controller on Ethereum sends it in a bridge message. The bridge accepts the release while it
/// is paused or while it is executing a message, so the owner's message carries the release alone
/// and the bridge is never paused: it has no pauser, and a pause set in one message could not be
/// lifted by another. If the execution reverts, the bridge keeps the owner's message as RETRIABLE,
/// and with recall disabled, as on Taiko, anyone can retry it for as long as the expiry of the
/// release allows.
/// @dev The Taiko bridge has no pauser and no quota manager, like the live one. Its signal service
/// accepts every proof, so a forged message verifies and only the bridge's own records hold a
/// message back.
/// @dev The tests whose name contains `Hazard` pin how the recovery goes wrong on this path. They
/// document behaviour to avoid, not behaviour to rely on.
/// @custom:security-contact security@taiko.xyz
contract TestDelegateController_clearProcessedIds is Layer2Test {
    /// @dev The slot of `Bridge._processedIds`, see `Bridge_Layout.sol`.
    uint256 private constant _PROCESSED_IDS_SLOT = 257;

    /// @dev The ID a forged message takes on Taiko.
    uint64 private constant _FORGED_ID = 7;

    /// @dev An ID that no message has taken when the owner's release names it, by mistake.
    uint64 private constant _UNTAKEN_ID = 21;

    /// @dev The Ether value of the genuine messages.
    uint256 private constant _VALUE = 1 ether;

    /// @dev How long after it is sent a release stays usable, in the tests of the expiry.
    uint64 private constant _RELEASE_WINDOW = 1 hours;

    /// @dev An expiry that never passes, for the tests that are not about the expiry.
    uint64 private constant _NO_EXPIRY = type(uint64).max;

    // Contracts on Ethereum
    address private _daoController = randAddress();

    // Contracts on Taiko
    SignalService private _tSignalService;
    Bridge private _tBridge;
    DelegateController private _tDelegateController;

    /// @dev Registers an Ethereum bridge for the Taiko bridge to accept messages from.
    function setUpOnEthereum() internal override {
        register("bridge", randAddress());
    }

    /// @dev Deploys the Taiko bridge and hands it to the DelegateController, as on mainnet.
    function setUpOnTaiko() internal override {
        _tSignalService = deploySignalServiceWithoutProof(
            address(this),
            address(uint160(uint256(keccak256("REMOTE_SIGNAL_SERVICE_LAYER2")))),
            deployer
        );
        _tBridge = deployBridge(
            address(
                new Bridge(
                    address(resolver), address(_tSignalService), address(0), address(0), false
                )
            )
        );
        _tDelegateController =
            deployDelegateController(ethereumChainId, address(_tBridge), _daoController);

        _tBridge.transferOwnership(address(_tDelegateController));
        _tDelegateController.acceptOwnershipOf(address(_tBridge));
        vm.deal(address(_tBridge), 100 ether);
    }

    // ---------------------------------------------------------------
    // clearProcessedIds
    // ---------------------------------------------------------------

    /// @notice One message from the DAO controller that carries nothing but the release frees a
    /// forged message's ID on a bridge that has no pauser. The release is accepted because it is
    /// made from inside the bridge's own `processMessage`, and the bridge is never paused.
    /// Afterwards the ID is free for the genuine message, the forged message is marked DONE, and
    /// the owner's message itself is recorded as processed.
    function test_clearProcessedIds_OwnerActingThroughTheBridgeReleasesWithoutPausing()
        public
        onTaiko
    {
        assertEq(_tBridge.owner(), address(_tDelegateController));
        assertEq(_tBridge.pauser(), address(0));
        IBridge.Message memory forged = _ethereumMessage(_FORGED_ID, David, 5 ether);
        IBridge.Message memory genuine = _ethereumMessage(_FORGED_ID, Zachary, _VALUE);
        bytes32 forgedHash = _tBridge.hashMessage(forged);

        assertEq(uint8(_process(forged)), uint8(IBridge.Status.DONE));
        assertEq(David.balance, 5 ether);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(genuine);

        // The release carries an expiry shortly after its planned execution.
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        Controller.Action[] memory actions = _releaseActions(_one(forged), expiry);
        assertEq(actions.length, 1, "actions of the recovery message");

        // Outside a message, the same call by the owner is refused: the bridge is not paused.
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(address(_tDelegateController));
        _tBridge.clearProcessedIds(_one(forged), expiry);

        IBridge.Message memory release = _governanceMessage(_FORGED_ID + 1, 1, actions);
        bytes32 releaseHash = _tBridge.hashMessage(release);

        vm.recordLogs();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(forgedHash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(ethereumChainId, _FORGED_ID, forgedHash);
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(releaseHash, IBridge.Status.DONE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) = _tBridge.processMessage(release, "");

        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK));
        _assertNeverPaused();
        assertEq(_tDelegateController.lastExecutionId(), 1);

        // The forged message is marked and its ID released.
        assertEq(uint8(_tBridge.messageStatus(forgedHash)), uint8(IBridge.Status.DONE));
        assertFalse(_isIdMarked(_FORGED_ID));
        assertEq(uint8(_tBridge.getMessageStatus(genuine)), uint8(IBridge.Status.NEW));

        // The owner's own message was recorded after its invocation returned, on the bitmap, in
        // the word the release had just written.
        _assertMessageDelivered(_tBridge, release);
        assertTrue(_isIdMarked(_FORGED_ID + 1));
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(release);

        // The genuine message is processed, and the forged one is not processed again.
        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, _VALUE);
        _assertMessageDelivered(_tBridge, genuine);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(forged);

        assertEq(Zachary.balance, _VALUE);
        assertEq(David.balance, 5 ether);
    }

    /// @notice After a release made from inside a message, the bridge keeps delivering the
    /// owner's messages, because nothing paused it: a second release, of another forged message's
    /// ID, goes through the same way. A message that repeats the first release fails as a whole
    /// and is left RETRIABLE, and the genuine message that took the released ID keeps it.
    function test_clearProcessedIds_OwnerMessagesAfterAReleaseAreStillDelivered() public onTaiko {
        IBridge.Message memory forged = _ethereumMessage(_FORGED_ID, David, 5 ether);
        IBridge.Message memory otherForged = _ethereumMessage(_FORGED_ID + 2, David, 5 ether);
        IBridge.Message memory genuine = _ethereumMessage(_FORGED_ID, Zachary, _VALUE);
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        _process(forged);
        _process(otherForged);

        _deliverRelease(_FORGED_ID + 1, 1, forged, expiry);
        assertFalse(_isIdMarked(_FORGED_ID));
        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));

        _deliverRelease(_FORGED_ID + 3, 2, otherForged, expiry);
        assertEq(_tDelegateController.lastExecutionId(), 2);
        assertFalse(_isIdMarked(_FORGED_ID + 2));

        // The repeat is refused inside the invocation, so the whole message fails.
        IBridge.Message memory repeat =
            _governanceMessage(_FORGED_ID + 4, 3, _releaseActions(_one(forged), expiry));
        vm.recordLogs();
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) = _tBridge.processMessage(repeat, "");

        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_FAILED));
        _assertNeverPaused();
        assertEq(_tDelegateController.lastExecutionId(), 2);
        assertTrue(_isIdMarked(_FORGED_ID));
        _assertMessageDelivered(_tBridge, genuine);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(genuine);
        assertEq(Zachary.balance, _VALUE);
        assertEq(David.balance, 10 ether);
    }

    /// @notice The batch that was needed while the release only ran on a paused bridge still
    /// works: one message that pauses the bridge, releases the ID and unpauses it. The pause is
    /// lifted inside the same execution, so the bridge is running afterwards and the genuine
    /// message is processed.
    function test_clearProcessedIds_PauseReleaseUnpauseInOneMessageStillWorks() public onTaiko {
        IBridge.Message memory forged = _ethereumMessage(_FORGED_ID, David, 5 ether);
        IBridge.Message memory genuine = _ethereumMessage(_FORGED_ID, Zachary, _VALUE);
        bytes32 forgedHash = _tBridge.hashMessage(forged);
        _process(forged);

        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        Controller.Action[] memory actions = new Controller.Action[](3);
        actions[0] = _bridgeAction(abi.encodeCall(EssentialContract.pause, ()));
        actions[1] = _releaseActions(_one(forged), expiry)[0];
        actions[2] = _bridgeAction(abi.encodeCall(EssentialContract.unpause, ()));
        IBridge.Message memory release = _governanceMessage(_FORGED_ID + 1, 0, actions);

        vm.expectEmit();
        emit EssentialContract.Paused(address(_tDelegateController));
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(forgedHash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(ethereumChainId, _FORGED_ID, forgedHash);
        vm.expectEmit();
        emit EssentialContract.Unpaused(address(_tDelegateController));
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(_tBridge.hashMessage(release), IBridge.Status.DONE);
        assertEq(uint8(_process(release)), uint8(IBridge.Status.DONE));

        assertFalse(_tBridge.paused(), "bridge left paused");
        assertEq(uint8(_tBridge.messageStatus(forgedHash)), uint8(IBridge.Status.DONE));
        assertFalse(_isIdMarked(_FORGED_ID));
        _assertMessageDelivered(_tBridge, release);

        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, _VALUE);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(forged);
    }

    // ---------------------------------------------------------------
    // A release left RETRIABLE
    // ---------------------------------------------------------------

    /// @notice What the expiry is for. The owner's batch named an ID that nothing had taken, so
    /// its release reverted and the bridge keeps the batch as a RETRIABLE message that nobody can
    /// fail. The genuine message with that ID has been delivered since. One second past the
    /// expiry, and at any time after, retrying the batch reverts whoever calls: the release is
    /// not applied, and the genuine message keeps its ID and cannot be processed a second time.
    function test_retryMessage_RevertWhen_ParkedReleaseHasExpired() public onTaiko {
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        (IBridge.Message memory parked,, IBridge.Message memory genuine) =
            _parkReleaseOfUntakenId(0, expiry);
        uint256 bridgeBalance = address(_tBridge).balance;

        uint256[3] memory later =
            [uint256(expiry) + 1, uint256(expiry) + 365 days, uint256(type(uint64).max)];
        for (uint256 i; i < later.length; ++i) {
            vm.warp(later[i]);

            // (d) A relayer, the message's owner, and the owner making a last attempt.
            vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
            vm.prank(Carol);
            _tBridge.retryMessage(parked, false);
            vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
            vm.prank(parked.destOwner);
            _tBridge.retryMessage(parked, false);
            vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
            vm.prank(parked.destOwner);
            _tBridge.retryMessage(parked, true);

            _assertReleaseNotApplied(parked, genuine, bridgeBalance);
        }
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: the expiry bounds the window,
    /// it does not close it. Up to and including the second of the expiry, anyone can retry the
    /// owner's parked batch. By then the genuine message has taken the listed ID, so the release
    /// goes through, clears the genuine message's bit, and the genuine message is paid again.
    /// @dev The release lists a message that was never passed before, under an ID that is marked
    /// now, which is all `clearProcessedIds` can check. The sender of the genuine message can be
    /// the one who retries. Hence a short expiry, and every listed ID checked against the bitmap
    /// before the batch is sent.
    function test_retryMessage_Hazard_ParkedReleaseRetriedBeforeItsExpiryReleasesGenuineMessagesId()
        public
        onTaiko
    {
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        (
            IBridge.Message memory parked,
            IBridge.Message memory listed,
            IBridge.Message memory genuine
        ) = _parkReleaseOfUntakenId(0, expiry);
        bytes32 parkedHash = _tBridge.hashMessage(parked);
        bytes32 listedHash = _tBridge.hashMessage(listed);
        uint256 bridgeBalance = address(_tBridge).balance;

        // (d) In the last second of the window, a relayer retries the batch. The release is
        // accepted from inside `retryMessage` as it is from inside `processMessage`.
        vm.warp(expiry);
        vm.recordLogs();
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(listedHash, IBridge.Status.DONE);
        vm.expectEmit();
        emit Bridge.ProcessedIdCleared(ethereumChainId, _UNTAKEN_ID, listedHash);
        vm.expectEmit();
        emit IBridge.MessageStatusChanged(parkedHash, IBridge.Status.DONE);
        vm.prank(Carol);
        _tBridge.retryMessage(parked, false);

        _assertNeverPaused();
        assertFalse(_isIdMarked(_UNTAKEN_ID));
        assertEq(uint8(_tBridge.getMessageStatus(genuine)), uint8(IBridge.Status.NEW));

        // The delivered message is accepted again and paid out again.
        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * _VALUE, "second delivery");
        assertEq(address(_tBridge).balance, bridgeBalance - _VALUE, "bridge paid twice");
    }

    /// @notice Inside the window the owner can take a parked batch out of circulation: a message
    /// that has the DelegateController mark the batch's own hash with `invalidateMessages`, which
    /// needs no pause. From then on a retry of the batch is refused, before the expiry as well,
    /// and the genuine message keeps its ID.
    function test_invalidateMessages_OwnerActingThroughTheBridgeDefusesParkedRelease()
        public
        onTaiko
    {
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        (IBridge.Message memory parked,, IBridge.Message memory genuine) =
            _parkReleaseOfUntakenId(0, expiry);
        bytes32 parkedHash = _tBridge.hashMessage(parked);
        uint256 bridgeBalance = address(_tBridge).balance;

        bytes32[] memory hashes = new bytes32[](1);
        hashes[0] = parkedHash;
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = _bridgeAction(abi.encodeCall(Bridge.invalidateMessages, (hashes)));
        IBridge.Message memory repair = _governanceMessage(_FORGED_ID + 2, 0, actions);

        vm.expectEmit();
        emit IBridge.MessageStatusChanged(parkedHash, IBridge.Status.DONE);
        assertEq(uint8(_process(repair)), uint8(IBridge.Status.DONE));
        assertEq(uint8(_tBridge.messageStatus(parkedHash)), uint8(IBridge.Status.DONE));
        assertFalse(_tBridge.paused());

        // Still inside the window, the batch can no longer be retried.
        assertLt(block.timestamp, expiry);
        address[2] memory callers = [Carol, parked.destOwner];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
            vm.prank(callers[i]);
            _tBridge.retryMessage(parked, false);
        }
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(parked.destOwner);
        _tBridge.retryMessage(parked, true);

        assertTrue(_isIdMarked(_UNTAKEN_ID));
        _assertMessageDelivered(_tBridge, genuine);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(genuine);
        assertEq(Zachary.balance, _VALUE);
        assertEq(address(_tBridge).balance, bridgeBalance);
    }

    /// @notice A parked batch that carries an execution ID stops being retriable as soon as the
    /// DelegateController executes another batch under that ID, which the corrected release does:
    /// the controller refuses the stale ID before any action runs. A batch sent with execution ID
    /// zero has no such end, see the hazard above.
    function test_retryMessage_RevertWhen_ParkedReleasesExecutionIdWasUsedByALaterBatch()
        public
        onTaiko
    {
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        (IBridge.Message memory parked,, IBridge.Message memory genuine) =
            _parkReleaseOfUntakenId(1, expiry);
        uint256 bridgeBalance = address(_tBridge).balance;

        // The corrected release, under the execution ID the parked batch failed to use.
        IBridge.Message memory forged = _ethereumMessage(_FORGED_ID, David, 5 ether);
        IBridge.Message memory corrected =
            _governanceMessage(_FORGED_ID + 2, 1, _releaseActions(_one(forged), expiry));
        assertEq(uint8(_process(corrected)), uint8(IBridge.Status.DONE));
        assertEq(_tDelegateController.lastExecutionId(), 1);
        assertFalse(_isIdMarked(_FORGED_ID));

        // Inside the window, with the listed ID marked by the genuine message, the retry would
        // release it. The controller turns the batch away.
        assertLt(block.timestamp, expiry);
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Carol);
        _tBridge.retryMessage(parked, false);
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(parked.destOwner);
        _tBridge.retryMessage(parked, true);

        _assertReleaseNotApplied(parked, genuine, bridgeBalance);
        assertEq(_tDelegateController.lastExecutionId(), 1);
    }

    // ---------------------------------------------------------------
    // A corrected release left RETRIABLE
    // ---------------------------------------------------------------

    /// @notice What the handled entry of `invalidateMessages` is for. A release was sent with one
    /// field of the forged message wrong, and a second batch with the right message found the ID
    /// free, reverted and is kept as RETRIABLE. The owner then marks the forged hash with
    /// `invalidateMessages`, and the genuine message takes the ID. From then on a retry of the
    /// second batch reverts whoever calls, inside the window of its expiry as well: the release
    /// is not applied, and the genuine message stays processed once.
    function test_retryMessage_RevertWhen_ParkedReleaseListsHashMarkedByInvalidateMessages()
        public
        onTaiko
    {
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        (IBridge.Message memory parked, IBridge.Message memory forged) =
            _parkCorrectedRelease(expiry);
        IBridge.Message memory genuine = _ethereumMessage(_FORGED_ID, Zachary, _VALUE);
        bytes32 forgedHash = _tBridge.hashMessage(forged);

        // 3. The owner marks the forged hash.
        bytes32[] memory hashes = new bytes32[](1);
        hashes[0] = forgedHash;
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = _bridgeAction(abi.encodeCall(Bridge.invalidateMessages, (hashes)));
        assertEq(
            uint8(_process(_governanceMessage(_FORGED_ID + 3, 0, actions))),
            uint8(IBridge.Status.DONE)
        );
        assertEq(uint8(_tBridge.messageStatus(forgedHash)), uint8(IBridge.Status.DONE));

        // 4. The genuine message takes the ID.
        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, _VALUE);
        assertTrue(_isIdMarked(_FORGED_ID));
        uint256 bridgeBalance = address(_tBridge).balance;

        // 5. The batch of step 2 is retried inside its window, up to the last second. It lists
        // a message that `clearProcessedIds` was never given, under an ID that is marked, and
        // runs in any order: only the handled entry stands in its way.
        uint256[2] memory timestamps = [block.timestamp, uint256(expiry)];
        for (uint256 i; i < timestamps.length; ++i) {
            vm.warp(timestamps[i]);
            vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
            vm.prank(Carol);
            _tBridge.retryMessage(parked, false);
            vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
            vm.prank(parked.destOwner);
            _tBridge.retryMessage(parked, true);

            _assertReleaseNotApplied(parked, genuine, bridgeBalance);
        }
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: the mark has to land before
    /// the genuine message does. If the genuine message takes the ID while the forged hash is
    /// still unmarked, anyone can retry the corrected batch that was left RETRIABLE: its release
    /// goes through, clears the genuine message's bit, and the genuine message is paid again.
    /// @dev Until `invalidateMessages` has run, the batch is only bounded by its expiry.
    function test_retryMessage_Hazard_ParkedCorrectedReleaseRetriedBeforeTheMarkPaysGenuineTwice()
        public
        onTaiko
    {
        uint64 expiry = uint64(block.timestamp) + _RELEASE_WINDOW;
        (IBridge.Message memory parked,) = _parkCorrectedRelease(expiry);
        IBridge.Message memory genuine = _ethereumMessage(_FORGED_ID, Zachary, _VALUE);

        // 4. The genuine message takes the ID, with step 3 still to come.
        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, _VALUE);
        uint256 bridgeBalance = address(_tBridge).balance;

        // 5. A relayer retries the batch.
        vm.prank(Carol);
        _tBridge.retryMessage(parked, false);
        assertFalse(_isIdMarked(_FORGED_ID));

        assertEq(uint8(_process(genuine)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * _VALUE, "second delivery");
        assertEq(address(_tBridge).balance, bridgeBalance - _VALUE, "bridge paid twice");
    }

    // ---------------------------------------------------------------
    // Hazards on this path
    // ---------------------------------------------------------------

    /// @notice HAZARD, pinned so that it is not mistaken for safe: on this path the bridge must
    /// not be paused by a message of its own, which the release no longer needs. Once a message
    /// has paused the bridge, the bridge delivers no further message, neither the release nor one
    /// that would unpause it, and nobody but the owner, who can only act through the bridge, may
    /// unpause it.
    function test_clearProcessedIds_Hazard_PausingInASeparateMessageLocksTheOwnerOut()
        public
        onTaiko
    {
        IBridge.Message memory forged = _ethereumMessage(_FORGED_ID, David, 5 ether);
        _process(forged);

        // The runbook of a chain with a direct owner, step by step: first only pause...
        Controller.Action[] memory pause = new Controller.Action[](1);
        pause[0] = _bridgeAction(abi.encodeCall(EssentialContract.pause, ()));
        assertEq(
            uint8(_process(_governanceMessage(_FORGED_ID + 1, 0, pause))),
            uint8(IBridge.Status.DONE)
        );
        assertTrue(_tBridge.paused());

        // ...then the release cannot be delivered, by a relayer or by the message's owner,
        // with or without an unpause after it, and neither can a message that only unpauses.
        Controller.Action[] memory unpause = new Controller.Action[](1);
        unpause[0] = _bridgeAction(abi.encodeCall(EssentialContract.unpause, ()));
        Controller.Action[] memory releaseAndUnpause = new Controller.Action[](2);
        releaseAndUnpause[0] = _releaseActions(_one(forged), _NO_EXPIRY)[0];
        releaseAndUnpause[1] = unpause[0];

        IBridge.Message[3] memory undeliverable = [
            _governanceMessage(_FORGED_ID + 2, 0, _releaseActions(_one(forged), _NO_EXPIRY)),
            _governanceMessage(_FORGED_ID + 3, 0, releaseAndUnpause),
            _governanceMessage(_FORGED_ID + 4, 0, unpause)
        ];
        for (uint256 i; i < undeliverable.length; ++i) {
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            _process(undeliverable[i]);
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            vm.prank(undeliverable[i].destOwner);
            _tBridge.processMessage(undeliverable[i], "");
        }

        // Nobody else can unpause the bridge.
        address[3] memory others = [deployer, Carol, _daoController];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(others[i]);
            _tBridge.unpause();
        }
        assertTrue(_tBridge.paused());
        assertTrue(_isIdMarked(_FORGED_ID));
    }

    /// @notice HAZARD, pinned so that it is not mistaken for safe: a forged message that takes the
    /// ID the Ethereum bridge assigns to the owner's recovery message blocks that message like
    /// any other. The owner has to send again, and the first message that arrives under a free ID
    /// can release the IDs of the forged messages, the one that blocked the recovery included.
    function test_clearProcessedIds_Hazard_ForgedMessageOnTheRecoveryMessagesIdBlocksIt()
        public
        onTaiko
    {
        IBridge.Message memory forged = _ethereumMessage(_FORGED_ID, David, 5 ether);
        IBridge.Message memory squatter = _ethereumMessage(_FORGED_ID + 1, David, 5 ether);
        _process(forged);
        _process(squatter);

        // The recovery message carries the next ID of the Ethereum bridge, which is taken.
        IBridge.Message memory blocked =
            _governanceMessage(_FORGED_ID + 1, 0, _releaseActions(_one(forged), _NO_EXPIRY));
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(blocked);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        vm.prank(blocked.destOwner);
        _tBridge.processMessage(blocked, "");
        assertTrue(_isIdMarked(_FORGED_ID));

        // Sent again, under the ID after it, the recovery goes through and frees both IDs.
        IBridge.Message[] memory both = new IBridge.Message[](2);
        both[0] = forged;
        both[1] = squatter;
        IBridge.Message memory resent =
            _governanceMessage(_FORGED_ID + 2, 0, _releaseActions(both, _NO_EXPIRY));
        assertEq(uint8(_process(resent)), uint8(IBridge.Status.DONE));

        assertFalse(_tBridge.paused());
        assertFalse(_isIdMarked(_FORGED_ID));
        assertFalse(_isIdMarked(_FORGED_ID + 1));
        _assertMessageDelivered(_tBridge, resent);

        // The blocked message is deliverable now. Its own release is a repeat by then, so its
        // invocation fails and it is left RETRIABLE.
        assertEq(uint8(_process(blocked)), uint8(IBridge.Status.RETRIABLE));
        assertFalse(_tBridge.paused());
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Builds an Ether message from Ethereum to Taiko, owned by Bob on both chains, that a
    /// relayer may process.
    /// @param _id The message ID.
    /// @param _to The recipient on Taiko.
    /// @param _value The Ether value.
    /// @return message_ The message.
    function _ethereumMessage(
        uint64 _id,
        address _to,
        uint256 _value
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_.id = _id;
        message_.gasLimit = 1_000_000;
        message_.from = Bob;
        message_.srcChainId = ethereumChainId;
        message_.srcOwner = Bob;
        message_.destChainId = taikoChainId;
        message_.destOwner = Bob;
        message_.to = _to;
        message_.value = _value;
    }

    /// @dev Builds the message the DAO controller on Ethereum sends to have the DelegateController
    /// execute a batch of actions.
    /// @param _id The message ID.
    /// @param _executionId The execution ID of the batch, zero for a batch that may run in any
    /// order.
    /// @param _actions The actions.
    /// @return message_ The message.
    function _governanceMessage(
        uint64 _id,
        uint64 _executionId,
        Controller.Action[] memory _actions
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_.id = _id;
        message_.gasLimit = 3_000_000;
        message_.from = _daoController;
        message_.srcChainId = ethereumChainId;
        message_.srcOwner = _daoController;
        message_.destChainId = taikoChainId;
        message_.destOwner = Bob;
        message_.to = address(_tDelegateController);
        message_.data = abi.encodeCall(
            DelegateController.onMessageInvocation,
            (abi.encodePacked(_executionId, abi.encode(_actions)))
        );
    }

    /// @dev The recovery message of a bridge whose owner acts through it: the single call to
    /// `clearProcessedIds`, with no pause around it.
    /// @param _forged The forged messages whose IDs are released.
    /// @param _expiry The last timestamp at which the bridge accepts the release.
    /// @return actions_ The one action.
    function _releaseActions(
        IBridge.Message[] memory _forged,
        uint64 _expiry
    )
        private
        view
        returns (Controller.Action[] memory actions_)
    {
        actions_ = new Controller.Action[](1);
        actions_[0] = _bridgeAction(abi.encodeCall(Bridge.clearProcessedIds, (_forged, _expiry)));
    }

    /// @dev Has a relayer deliver the owner's recovery message for one forged message, and asserts
    /// that it was executed and recorded and that the bridge was not paused on the way.
    /// @param _id The ID of the owner's message.
    /// @param _executionId The execution ID of the owner's batch.
    /// @param _forged The forged message whose ID is released.
    /// @param _expiry The expiry of the release.
    function _deliverRelease(
        uint64 _id,
        uint64 _executionId,
        IBridge.Message memory _forged,
        uint64 _expiry
    )
        private
    {
        IBridge.Message memory release =
            _governanceMessage(_id, _executionId, _releaseActions(_one(_forged), _expiry));
        vm.recordLogs();
        assertEq(uint8(_process(release)), uint8(IBridge.Status.DONE));
        _assertNeverPaused();
        _assertMessageDelivered(_tBridge, release);
    }

    /// @dev Asserts that the bridge is not paused and has emitted neither `Paused` nor `Unpaused`
    /// in the logs recorded since `vm.recordLogs()`, which it would have if a message had paused
    /// and unpaused it in between.
    function _assertNeverPaused() private {
        assertFalse(_tBridge.paused(), "bridge paused");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(_tBridge)) continue;
            assertTrue(logs[i].topics[0] != EssentialContract.Paused.selector, "bridge was paused");
            assertTrue(
                logs[i].topics[0] != EssentialContract.Unpaused.selector, "bridge was unpaused"
            );
        }
    }

    /// @dev Steps (a) to (c) of a release that is left RETRIABLE. (a) A forged message has taken
    /// `_FORGED_ID`, and the owner's batch names it under `_UNTAKEN_ID`, which nothing has taken:
    /// the release reverts, and the bridge keeps the owner's message as RETRIABLE. (b) Recall is disabled, so the message cannot be failed and stays
    /// retriable by anyone. (c) The genuine message with `_UNTAKEN_ID` is delivered.
    /// @param _executionId The execution ID of the owner's batch.
    /// @param _expiry The expiry of the release.
    /// @return parked_ The owner's message, left RETRIABLE.
    /// @return listed_ The message the release lists, which was never processed.
    /// @return genuine_ The genuine message that has taken the listed ID.
    function _parkReleaseOfUntakenId(
        uint64 _executionId,
        uint64 _expiry
    )
        private
        returns (
            IBridge.Message memory parked_,
            IBridge.Message memory listed_,
            IBridge.Message memory genuine_
        )
    {
        _process(_ethereumMessage(_FORGED_ID, David, 5 ether));

        // (a)
        listed_ = _ethereumMessage(_UNTAKEN_ID, David, 5 ether);
        parked_ = _governanceMessage(
            _FORGED_ID + 1, _executionId, _releaseActions(_one(listed_), _expiry)
        );
        bytes32 parkedHash = _tBridge.hashMessage(parked_);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) = _tBridge.processMessage(parked_, "");

        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_FAILED));
        assertEq(uint8(_tBridge.messageStatus(parkedHash)), uint8(IBridge.Status.RETRIABLE));
        assertFalse(_tBridge.paused(), "bridge left paused");
        assertEq(_tDelegateController.lastExecutionId(), 0);
        assertTrue(_isIdMarked(_FORGED_ID));
        assertFalse(_isIdMarked(_UNTAKEN_ID));

        // (b) Nobody can take the message out of RETRIABLE: failing it is disabled, and a last
        // attempt by its owner fails like any retry while the listed ID is free.
        assertFalse(_tBridge.recallEnabled());
        vm.expectRevert(Bridge.B_RECALL_DISABLED.selector);
        vm.prank(parked_.destOwner);
        _tBridge.failMessage(parked_);
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(parked_.destOwner);
        _tBridge.retryMessage(parked_, true);
        vm.expectRevert(Bridge.B_RETRY_FAILED.selector);
        vm.prank(Carol);
        _tBridge.retryMessage(parked_, false);
        assertEq(uint8(_tBridge.messageStatus(parkedHash)), uint8(IBridge.Status.RETRIABLE));

        // (c)
        genuine_ = _ethereumMessage(_UNTAKEN_ID, Zachary, _VALUE);
        assertEq(uint8(_process(genuine_)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, _VALUE);
        _assertMessageDelivered(_tBridge, genuine_);
        assertTrue(_isIdMarked(_UNTAKEN_ID));
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(genuine_);
    }

    /// @dev Steps 1 and 2 of a corrected release that is left RETRIABLE. 1. A forged message has
    /// taken `_FORGED_ID`, and the owner's first release names it with one field wrong: the
    /// release is accepted and frees the ID, and the forged message's own hash stays unmarked.
    /// 2. A second batch names the right message. Its ID is no longer marked, so the release
    /// reverts, and the bridge keeps the batch as RETRIABLE.
    /// @param _expiry The expiry of both releases.
    /// @return parked_ The second batch, left RETRIABLE.
    /// @return forged_ The forged message.
    function _parkCorrectedRelease(uint64 _expiry)
        private
        returns (IBridge.Message memory parked_, IBridge.Message memory forged_)
    {
        forged_ = _ethereumMessage(_FORGED_ID, David, 5 ether);
        _process(forged_);

        // 1.
        IBridge.Message memory wrong = _ethereumMessage(_FORGED_ID, David, 5 ether);
        wrong.gasLimit += 1;
        assertEq(
            uint8(
                _process(
                    _governanceMessage(_FORGED_ID + 1, 0, _releaseActions(_one(wrong), _expiry))
                )
            ),
            uint8(IBridge.Status.DONE)
        );
        assertFalse(_isIdMarked(_FORGED_ID));
        assertEq(
            uint8(_tBridge.messageStatus(_tBridge.hashMessage(forged_))), uint8(IBridge.Status.NEW)
        );

        // 2.
        parked_ = _governanceMessage(_FORGED_ID + 2, 0, _releaseActions(_one(forged_), _expiry));
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) = _tBridge.processMessage(parked_, "");
        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_FAILED));
        assertEq(
            uint8(_tBridge.messageStatus(_tBridge.hashMessage(parked_))),
            uint8(IBridge.Status.RETRIABLE)
        );
    }

    /// @dev Asserts that the parked release has not been applied: the owner's message is still
    /// RETRIABLE, the bridge is running, and the genuine message keeps its ID, cannot be processed
    /// again and was paid once.
    /// @param _parked The owner's message.
    /// @param _genuine The genuine message.
    /// @param _bridgeBalance The bridge's balance after the genuine message was delivered.
    function _assertReleaseNotApplied(
        IBridge.Message memory _parked,
        IBridge.Message memory _genuine,
        uint256 _bridgeBalance
    )
        private
    {
        assertEq(
            uint8(_tBridge.messageStatus(_tBridge.hashMessage(_parked))),
            uint8(IBridge.Status.RETRIABLE)
        );
        assertFalse(_tBridge.paused(), "bridge left paused");
        assertTrue(_isIdMarked(_genuine.id));
        _assertMessageDelivered(_tBridge, _genuine);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(_genuine);
        assertEq(Zachary.balance, _VALUE);
        assertEq(address(_tBridge).balance, _bridgeBalance);
    }

    /// @dev Builds an action that calls the Taiko bridge.
    /// @param _data The calldata.
    /// @return action_ The action.
    function _bridgeAction(bytes memory _data)
        private
        view
        returns (Controller.Action memory action_)
    {
        action_ = Controller.Action({ target: address(_tBridge), value: 0, data: _data });
    }

    /// @dev Has the relayer Carol process a message on the Taiko bridge without a proof.
    /// @param _message The message.
    /// @return status_ The status `processMessage` returned.
    function _process(IBridge.Message memory _message) private returns (IBridge.Status status_) {
        vm.prank(Carol);
        (status_,) = _tBridge.processMessage(_message, "");
    }

    /// @dev Wraps a message in an array of one.
    /// @param _message The message.
    /// @return messages_ The array.
    function _one(IBridge.Message memory _message)
        private
        pure
        returns (IBridge.Message[] memory messages_)
    {
        messages_ = new IBridge.Message[](1);
        messages_[0] = _message;
    }

    /// @dev Reads from the Taiko bridge's storage whether its processed-ID bitmap has an ID of
    /// Ethereum's marked: one bit per ID, in the word `id / 256` of the mapping at slot 257.
    /// @param _id The message ID.
    /// @return marked_ True if the bit of the ID is set.
    function _isIdMarked(uint64 _id) private view returns (bool marked_) {
        bytes32 wordsSlot = keccak256(abi.encode(uint256(ethereumChainId), _PROCESSED_IDS_SLOT));
        bytes32 wordSlot = keccak256(abi.encode(uint256(_id) >> 8, wordsSlot));
        marked_ = (uint256(vm.load(address(_tBridge), wordSlot)) >> (_id & 255)) & 1 == 1;
    }
}
