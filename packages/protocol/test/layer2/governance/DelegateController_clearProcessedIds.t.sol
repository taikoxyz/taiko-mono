// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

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
/// controller on Ethereum sends it in a bridge message. The release only runs on a paused bridge,
/// and a paused bridge delivers no message, so the owner's message has to pause the bridge,
/// release the IDs and unpause it in one execution. If that execution reverts, the bridge keeps
/// the owner's message as RETRIABLE, and with recall disabled, as on Taiko, anyone can retry it
/// for as long as the expiry of the release allows.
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

    /// @notice One message from the DAO controller makes the DelegateController pause the bridge,
    /// release a forged message's ID and unpause the bridge, all inside the bridge's own
    /// `processMessage`. Afterwards the bridge is running, the ID is free for the genuine message,
    /// the forged message is marked DONE, and the owner's message itself is recorded as processed.
    /// A second message that repeats the release fails as a whole and leaves the bridge running.
    function test_clearProcessedIds_OwnerActingThroughTheBridgePausesReleasesAndUnpauses()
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
        IBridge.Message memory release =
            _governanceMessage(_FORGED_ID + 1, 1, _releaseActions(_one(forged), expiry));
        bytes32 releaseHash = _tBridge.hashMessage(release);

        vm.expectEmit(address(_tBridge));
        emit EssentialContract.Paused(address(_tDelegateController));
        vm.expectEmit(address(_tBridge));
        emit IBridge.MessageStatusChanged(forgedHash, IBridge.Status.DONE);
        vm.expectEmit(address(_tBridge));
        emit Bridge.ProcessedIdCleared(ethereumChainId, _FORGED_ID, forgedHash);
        vm.expectEmit(address(_tBridge));
        emit EssentialContract.Unpaused(address(_tDelegateController));
        vm.expectEmit(address(_tBridge));
        emit IBridge.MessageStatusChanged(releaseHash, IBridge.Status.DONE);
        vm.prank(Carol);
        (IBridge.Status status, IBridge.StatusReason reason) = _tBridge.processMessage(release, "");

        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK));
        assertFalse(_tBridge.paused(), "bridge left paused");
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

        // A later message that repeats the release fails inside its invocation: the repeat is
        // refused, which undoes the pause before it, and the message is left RETRIABLE.
        IBridge.Message memory repeat =
            _governanceMessage(_FORGED_ID + 2, 2, _releaseActions(_one(forged), expiry));
        vm.prank(Carol);
        (status, reason) = _tBridge.processMessage(repeat, "");

        assertEq(uint8(status), uint8(IBridge.Status.RETRIABLE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_FAILED));
        assertFalse(_tBridge.paused(), "bridge left paused");
        assertEq(_tDelegateController.lastExecutionId(), 1);
        assertTrue(_isIdMarked(_FORGED_ID));
        _assertMessageDelivered(_tBridge, genuine);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        _process(genuine);
        assertEq(Zachary.balance, _VALUE);
        assertEq(David.balance, 5 ether);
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

        // (d) In the last second of the window, a relayer retries the batch.
        vm.warp(expiry);
        vm.expectEmit(address(_tBridge));
        emit EssentialContract.Paused(address(_tDelegateController));
        vm.expectEmit(address(_tBridge));
        emit IBridge.MessageStatusChanged(listedHash, IBridge.Status.DONE);
        vm.expectEmit(address(_tBridge));
        emit Bridge.ProcessedIdCleared(ethereumChainId, _UNTAKEN_ID, listedHash);
        vm.expectEmit(address(_tBridge));
        emit EssentialContract.Unpaused(address(_tDelegateController));
        vm.expectEmit(address(_tBridge));
        emit IBridge.MessageStatusChanged(parkedHash, IBridge.Status.DONE);
        vm.prank(Carol);
        _tBridge.retryMessage(parked, false);

        assertFalse(_tBridge.paused(), "bridge left paused");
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

        vm.expectEmit(address(_tBridge));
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
    // Hazards on this path
    // ---------------------------------------------------------------

    /// @notice HAZARD, pinned so that it is not mistaken for safe: on this path the pause must not
    /// be a message of its own. Once a message has paused the bridge, the bridge delivers no
    /// further message, the one that would release the IDs and unpause included, and nobody but
    /// the owner, who can only act through the bridge, may unpause it.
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

        // ...then the release cannot be delivered, by a relayer or by the message's owner.
        Controller.Action[] memory actions = new Controller.Action[](2);
        actions[0] =
            _bridgeAction(abi.encodeCall(Bridge.clearProcessedIds, (_one(forged), _NO_EXPIRY)));
        actions[1] = _bridgeAction(abi.encodeCall(EssentialContract.unpause, ()));
        IBridge.Message memory release = _governanceMessage(_FORGED_ID + 2, 0, actions);

        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        _process(release);
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        vm.prank(release.destOwner);
        _tBridge.processMessage(release, "");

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

    /// @dev The batch that releases message IDs on a bridge whose owner acts through it: pause,
    /// `clearProcessedIds`, unpause.
    /// @param _forged The forged messages whose IDs are released.
    /// @param _expiry The last timestamp at which the bridge accepts the release.
    /// @return actions_ The three actions.
    function _releaseActions(
        IBridge.Message[] memory _forged,
        uint64 _expiry
    )
        private
        view
        returns (Controller.Action[] memory actions_)
    {
        actions_ = new Controller.Action[](3);
        actions_[0] = _bridgeAction(abi.encodeCall(EssentialContract.pause, ()));
        actions_[1] = _bridgeAction(abi.encodeCall(Bridge.clearProcessedIds, (_forged, _expiry)));
        actions_[2] = _bridgeAction(abi.encodeCall(EssentialContract.unpause, ()));
    }

    /// @dev Steps (a) to (c) of a release that is left RETRIABLE. (a) A forged message has taken
    /// `_FORGED_ID`, and the owner's batch names it under `_UNTAKEN_ID`, which nothing has taken:
    /// the release reverts, the pause before it is undone, and the bridge keeps the owner's
    /// message as RETRIABLE. (b) Recall is disabled, so the message cannot be failed and stays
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
