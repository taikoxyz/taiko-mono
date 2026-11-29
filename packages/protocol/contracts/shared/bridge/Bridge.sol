// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../common/EssentialResolverContract.sol";
import "../libs/LibAddress.sol";
import "../libs/LibMath.sol";
import "../libs/LibNames.sol";
import "../libs/LibNetwork.sol";
import "../signal/ISignalService.sol";
import "./IBridge.sol";
import "./IQuotaManager.sol";

import "./Bridge_Layout.sol"; // DO NOT DELETE

/// @title Bridge
/// @notice See the documentation for {IBridge}.
/// @dev Labeled in address resolver as "bridge". Additionally, the code hash for the same address
/// on L1 and L2 may be different.
/// @notice On Taiko mainnet, the L1 bridge's initial balance at L2 genesis was 999,999,600 Ether.
/// Additionally, two other addresses had non-zero balances:
/// - 0x69AA0361Dbb0527d4F1e5312403Bd41788fe61Fe holds 199 Ether
/// - 0x00000968bfe78aa27cd380d629d61c89bd6b03e8 holds 1 Ether
/// Together, these three accounts back a total premint Ether balance of 999,999,800 on Taiko
/// Alethia layer 2. Initially, the plan was to mint 1,000,000,000 Ether, but a minor error
/// occurred. The combined balance of the L1 and L2 bridges must be no less than 999,999,800
/// Ether.
/// @custom:security-contact security@taiko.xyz
contract Bridge is EssentialResolverContract, IBridge {
    using LibMath for uint256;
    using LibAddress for address;

    struct ProcessingStats {
        uint32 gasUsedInFeeCalc;
        uint32 proofSize;
        // Always zero: the bridge no longer caches received signals. Kept so the
        // MessageProcessed event signature does not change.
        uint32 numCacheOps;
        bool processedByRelayer;
    }

    /// @dev A debug event for fine-tuning gas related constants in the future.
    event MessageProcessed(bytes32 indexed msgHash, Message message, ProcessingStats stats);

    /// @notice Emitted when `clearProcessedIds` releases a message ID in the processed-ID bitmap.
    /// @param srcChainId The source chain ID the message ID belongs to.
    /// @param id The released message ID.
    /// @param msgHash The hash of the message that had taken the ID, now marked `DONE`.
    event ProcessedIdCleared(uint64 indexed srcChainId, uint64 indexed id, bytes32 msgHash);

    /// @dev The amount of gas that will be deducted from message.gasLimit before calculating the
    /// invocation gas limit. This value should be fine-tuned with production data.
    uint32 public constant GAS_RESERVE = 800_000;

    /// @dev The gas overhead for both receiving and invoking a message, as well as the proof
    /// calldata cost.
    /// This value should be fine-tuned with production data.
    uint32 public constant GAS_OVERHEAD = 120_000;

    /// @notice The version of the processed-ID record this implementation keeps.
    /// @dev The upgrade floor. This implementation can only be replaced by one that answers this
    /// call with this version or a higher one, see `_authorizeUpgrade`. The pre-bitmap Bridge has
    /// no such function, so the proxy cannot be rolled back to it by accident. The check is a
    /// marker and not a proof: any contract that answers with a high enough number passes. A
    /// later implementation must keep this function and never report less.
    uint256 public constant PROCESSED_IDS_VERSION = 1;

    ///@dev The max proof size for a message to be processable by a relayer.
    uint256 public constant RELAYER_MAX_PROOF_BYTES = 200_000;

    /// @dev Gas limit for sending Ether, used as the CALL gas operand — a callee-only budget (a
    /// value-bearing CALL additionally grants the callee the unchanged 2,300 stipend). The
    /// figures below are historical transaction-level measurements that include the 21k intrinsic
    /// cost (an EOA callee consumes ~0 gas), so the callee-side margin is far larger than they
    /// suggest. Glamsterdam reprices state on two axes and both reach this budget. EIP-8038
    /// (state access) raises ACCOUNT_WRITE 6,700 -> 9,000 and COLD_ACCOUNT_ACCESS 2,600 -> 3,000,
    /// which this contract pays before forwarding, but it also raises STORAGE_WRITE 2,800 ->
    /// 10,000 in the frame doing the write: +7,100 on a cold existing-slot write, +7,200 on a
    /// warm one. EIP-8037 (state creation) meters a *fresh* slot as 64 state bytes * 1,530
    /// gas/byte = 97,920 of state gas; unless the transaction buys gas beyond the 16.7M
    /// per-transaction execution cap (which no realistic claim transaction does, leaving its
    /// state-gas reservoir empty), that charge also falls on the callee frame. A fresh cold slot
    /// therefore goes from 2,100 + 20,000 = 22,100 today to 2,100 + 10,000 + 97,920 = 110,020.
    /// A smart wallet writing one fresh slot on receive would run out of gas under the previous
    /// 35,000 cap, and since a failed send reverts processing its messages would become
    /// unclaimable. Preserving that wallet's budget costs 35,000 - 22,100 + 110,020 = 122,920;
    /// the cap was sized as 35,000 + 97,920 rounded up, before EIP-8038 was accounted for, and
    /// still clears that requirement with roughly 12,000 to spare.
    /// That margin is what this number buys, and it is NOT a general "fits before, fits after"
    /// guarantee — do not read it as one. Glamsterdam reprices enough distinct operations that a
    /// receive path within the old budget can exceed this one while looking modest. Account
    /// creation costs 120 state bytes = 183,600, so forwarding value to a never-used address or
    /// running CREATE fits today and not after. STORAGE_WRITE is charged on every departure from
    /// a slot's transaction-start value, and the restoring credit goes only to the transaction
    /// refund counter, so a slot driven away from that value repeatedly (x->y->x->z) bills 10,000
    /// each departure while the frame's own gas never gets the credit back — note this is per
    /// departure, not per write: a plain x->y->z pays the write once and WARM_ACCESS thereafter.
    /// A single extra warm existing-slot write in the receive path costs +7,200, which is already
    /// 60% of the margin above. Smaller effects add up rather than dominate: EXTCODESIZE now
    /// bills two warm accesses rather than one, but that is only +100 warm (+500 cold), so it
    /// takes on the order of 75 of them to matter. Recipients doing more than one fresh slot's
    /// worth of bookkeeping should be measured against the new schedule rather than assumed safe.
    /// Both EIP-8037 and EIP-8038 are still in Review; re-check every figure here before the
    /// fork.
    // - EOA gas used is < 21000
    // - For Loopring smart wallet, gas used is about 23000
    // - For Argent smart wallet on Ethereum, gas used is about 24000
    // - For Gnosis Safe wallet, gas used is about 28000
    uint256 private constant _SEND_ETHER_GAS_LIMIT = 135_000;

    /// @dev Place holder value stored in the context slots between message invocations.
    uint256 private constant _PLACEHOLDER = type(uint256).max;

    /// @dev The transient-storage slot of the call context: keccak256("bridge.ctx_slot"). The
    /// context spans three consecutive transient slots (msgHash, from, srcChainId).
    bytes32 private constant _CTX_SLOT =
        0xe4ece82196de19aabe639620d7f716c433d1348f96ce727c9989a982dbadc2b9;

    ISignalService public immutable signalService;
    IQuotaManager public immutable quotaManager;

    /// @dev Address authorized to pause/unpause alongside the owner, and to fund the bridge with
    /// plain Ether transfers via `receive`. Optional (may be zero, which disables direct funding).
    address public immutable pauser;

    /// @notice Whether `failMessage`, `recallMessage` and the FAILED branch of `retryMessage`
    /// are enabled.
    bool public immutable recallEnabled;

    /// @notice The next message ID.
    /// @dev Slot 1.
    uint64 private __reserved1;
    uint64 public nextMessageId;

    /// @notice Mapping to store the status of a message from its hash.
    /// @dev Slot 2.
    /// @dev A received message that its `processMessage` call delivers gets no entry here and
    /// reads as `NEW`: it is recorded in the processed-ID bitmap instead. Use `getMessageStatus`
    /// to read the status of any message.
    /// Only a received message left `RETRIABLE` gets an entry, which `retryMessage` and
    /// `failMessage` then update.
    mapping(bytes32 msgHash => Status status) public messageStatus;

    /// @dev Slots 3 and 4. Deprecated: the call context lives in transient storage (_CTX_SLOT);
    /// the storage slots are retained only for layout compatibility.
    Context private __ctx;

    /// @dev Slot 5.
    uint256 private __reserved2;

    /// @dev Slot 6.
    uint256 private __reserved3;

    /// @dev Slot 7. The processed-ID bitmap: one bit per received message, set once
    /// `processMessage` has handled it. 256 messages share a word, keyed by source chain and
    /// `id / 256`. A word is created by the first message that lands in it, so 255 of every 256
    /// messages rewrite an existing slot instead of creating one.
    /// @dev The bitmap is keyed by ID alone, so it only ever answers "has this ID been processed".
    /// Anything that must hold for one exact message, which is the RETRIABLE status that
    /// `retryMessage` and `failMessage` act on, stays in `messageStatus`, keyed by message hash.
    /// @dev Upgrade floor. A message delivered through the bitmap has no `messageStatus` entry
    /// and its signal stays provable forever, so an implementation that does not read this
    /// bitmap in `processMessage` would process every such message a second time. Once this
    /// implementation has been live, the proxy must never be upgraded, or rolled back, to an
    /// implementation that does not read the bitmap. `_authorizeUpgrade` enforces this through
    /// `PROCESSED_IDS_VERSION`.
    mapping(uint64 srcChainId => mapping(uint256 wordIndex => uint256 bits)) private _processedIds;

    /// @dev Slot 8. The hashes of the messages that `clearProcessedIds` or `invalidateMessages`
    /// has handled. `clearProcessedIds` refuses them: releasing the ID of a handled message
    /// again, after the genuine message with the same ID has been processed, would clear the
    /// genuine message's bit.
    mapping(bytes32 msgHash => bool cleared) private _clearedMessages;

    uint256[42] private __gap;

    // ---------------------------------------------------------------
    // Modifiers
    // ---------------------------------------------------------------

    modifier sameChain(uint64 _chainId) {
        _checkSameChain(_chainId);
        _;
    }

    modifier diffChain(uint64 _chainId) {
        _checkDiffChain(_chainId);
        _;
    }

    modifier whenRecallEnabled() {
        if (!recallEnabled) revert B_RECALL_DISABLED();
        _;
    }

    /// @notice Initializes the bridge's immutable state.
    /// @param _resolver The address of the resolver contract.
    /// @param _signalService The address of the signal service contract.
    /// @param _quotaManager The address of the quota manager contract. Optional (may be zero).
    /// @param _pauser Address authorized to pause/unpause alongside the owner, and to fund the
    /// bridge via plain Ether transfers. Optional (may be zero, which disables direct funding).
    /// @param _recallEnabled See `recallEnabled`.
    constructor(
        address _resolver,
        address _signalService,
        address _quotaManager,
        address _pauser,
        bool _recallEnabled
    )
        EssentialResolverContract(_resolver)
    {
        signalService = ISignalService(_signalService);
        quotaManager = IQuotaManager(_quotaManager);
        pauser = _pauser;
        recallEnabled = _recallEnabled;
    }

    // ---------------------------------------------------------------
    // External & Public Functions
    // ---------------------------------------------------------------

    /// @notice Accepts plain Ether transfers from the pauser to fund the bridge.
    /// @dev Reverts for any sender other than `pauser`, preventing arbitrary Ether deposits. The
    /// bridge is deployed behind a proxy, so the pauser must use `call` (which forwards all gas);
    /// the 2300-gas stipend of `transfer`/`send` is insufficient for the proxy's delegatecall.
    receive() external payable {
        require(msg.sender == pauser, B_PERMISSION_DENIED());
    }

    /// @notice Initializes the contract.
    /// @param _owner The owner of this contract. msg.sender will be used if this value is zero.
    function init(address _owner) external initializer {
        __Essential_init(_owner);
    }

    /// @notice This function shall be called by previously deployed contracts.
    function init2() external onlyOwner reinitializer(2) {
        // reset some previously used slots for future reuse
        __reserved1 = 0;
        __reserved2 = 0;
        __reserved3 = 0;
    }

    /// @notice Invalidates stale bridge messages by marking them done.
    /// @dev Intended for one-time recovery on already deployed contracts. Each listed message hash
    /// is force-marked as `DONE`, preventing retries and later processing as a new message.
    /// @dev Marks message hashes only. It does not release a message ID that a forged message
    /// took in the processed-ID bitmap; `clearProcessedIds` does that. Unlike
    /// `invalidateMessages`, it does not record the hashes as handled, so a message marked here
    /// can still be passed to `clearProcessedIds`.
    /// @param _msgHashes The hashes of the messages to invalidate.
    function init3(bytes32[] calldata _msgHashes) external onlyOwner reinitializer(3) {
        _markDone(_msgHashes);
    }

    /// @notice Marks messages `DONE` by hash, so that they can never be processed, retried or
    /// failed, and can never be passed to `clearProcessedIds` afterwards.
    /// @dev The repair for a wrong `clearProcessedIds` call. If a release was sent with a
    /// message that is not exactly the forged one, the forged message's own hash stays unmarked
    /// while its ID is released. That hash must not be passed to `clearProcessedIds` afterwards:
    /// by then a genuine message may have taken the ID, and releasing it again would let the
    /// genuine message be processed a second time. Marking the hash here also records it as
    /// handled, so that such a release is refused, including one in a message that is already
    /// on its way.
    /// @dev A hash marked here can therefore no longer release its ID. To release an ID, call
    /// `clearProcessedIds` first; it marks the hash itself.
    /// @dev Does not touch the processed-ID bitmap.
    /// @param _msgHashes The hashes of the messages to mark.
    function invalidateMessages(bytes32[] calldata _msgHashes) external onlyOwner {
        for (uint256 i; i < _msgHashes.length; ++i) {
            _clearedMessages[_msgHashes[i]] = true;
        }
        _markDone(_msgHashes);
    }

    /// @notice Releases message IDs that forged messages have taken in the processed-ID bitmap.
    /// @dev Recovery after a forged proof. `processMessage` records a message by its source chain
    /// and ID, so a forged message blocks the genuine message that the source chain later sends,
    /// or has already sent, under the same ID. For each forged message this clears the ID's bit,
    /// which lets the genuine message be processed, and marks the forged message's hash `DONE`,
    /// which keeps the forged message itself from being processed or retried again for as long
    /// as `processMessage` checks `messageStatus`.
    /// @dev Pass the forged messages exactly as they were given to `processMessage` on this
    /// chain, never the genuine messages from the source chain's `MessageSent` events. A message
    /// passed here can never be processed afterwards, and passing the genuine one would leave
    /// the forged one unmarked with its ID released, so it could be processed again.
    /// @dev The bitmap does not record which message took an ID, so this cannot check that the
    /// message passed is the one that did. Confirm it from the `MessageProcessed` event of the
    /// transaction that took the ID. Releasing an ID that a genuine message took would let that
    /// message be processed a second time.
    /// @dev A message can be passed only once. Without that rule, passing a forged message again
    /// after the genuine message with its ID has been processed would clear the genuine
    /// message's bit and let it be processed a second time.
    /// @dev Only callable while the bridge is paused, or while the bridge holds its reentrancy
    /// lock, which is how a call made from inside a message it is executing arrives. Either way
    /// no message can be processed during the release: a paused bridge processes none, and
    /// while the lock is held every other message is refused. An owner that can only act
    /// through this bridge, as the DelegateController on L2, therefore calls this from its
    /// message without pausing. It must never pause the bridge in a message of its own: a
    /// paused bridge cannot deliver the message that would unpause it.
    /// @dev A release has to carry an expiry. A release that reverts inside a bridge message,
    /// for example because it lists an ID that nothing has taken, leaves that message RETRIABLE,
    /// and anyone can retry it later. Once a genuine message has taken the listed ID, the retry
    /// would release it. The expiry bounds how long such a message stays usable, so set it
    /// shortly after the planned execution.
    /// @param _messages The forged messages whose IDs are released.
    /// @param _expiry The last timestamp at which this call is accepted.
    function clearProcessedIds(
        Message[] calldata _messages,
        uint64 _expiry
    )
        external
        onlyOwner
    {
        if (!paused() && !inNonReentrant()) revert INVALID_PAUSE_STATUS();
        if (block.timestamp > _expiry) revert B_RELEASE_EXPIRED();
        if (_messages.length == 0) revert B_INVALID_VALUE();
        for (uint256 i; i < _messages.length; ++i) {
            Message calldata message = _messages[i];
            if (message.destChainId != block.chainid) revert B_INVALID_CHAINID();

            bytes32 msgHash = hashMessage(message);
            if (_clearedMessages[msgHash]) revert B_INVALID_STATUS();
            _clearedMessages[msgHash] = true;

            mapping(uint256 wordIndex => uint256 bits) storage words =
                _processedIds[message.srcChainId];
            uint256 wordIndex = uint256(message.id) >> 8;
            uint256 mask = uint256(1) << (uint256(message.id) & 255);
            uint256 bits = words[wordIndex];
            if ((bits & mask) == 0) revert B_INVALID_STATUS();
            words[wordIndex] = bits & ~mask;

            messageStatus[msgHash] = Status.DONE;
            emit MessageStatusChanged(msgHash, Status.DONE);
            emit ProcessedIdCleared(message.srcChainId, message.id, msgHash);
        }
    }

    /// @inheritdoc IBridge
    function sendMessage(Message calldata _message)
        external
        payable
        override
        nonZeroAddr(_message.srcOwner)
        nonZeroAddr(_message.destOwner)
        nonZeroAddr(_message.to)
        diffChain(_message.destChainId)
        whenNotPaused
        nonReentrant
        returns (bytes32 msgHash_, Message memory message_)
    {
        if (_message.gasLimit == 0) {
            if (_message.fee != 0) revert B_INVALID_FEE();
        } else if (_invocationGasLimit(_message) == 0) {
            revert B_INVALID_GAS_LIMIT();
        }

        // Check if the destination chain is enabled.
        (bool destChainEnabled,) = isDestChainEnabled(_message.destChainId);

        // Verify destination chain.
        if (!destChainEnabled) revert B_INVALID_CHAINID();

        // Ensure the sent value matches the expected amount.
        if (_message.value + _message.fee != msg.value) revert B_INVALID_VALUE();

        message_ = _message;

        // Configure message details and send signal to indicate message sending.
        message_.id = nextMessageId++;
        message_.from = msg.sender;
        message_.srcChainId = uint64(block.chainid);

        msgHash_ = hashMessage(message_);

        emit MessageSent(msgHash_, message_);
        signalService.sendSignal(msgHash_);
    }

    /// @inheritdoc IBridge
    /// @dev A recall only returns what the message locked in `sendMessage`, so it consumes no
    /// Ether quota.
    function recallMessage(
        Message calldata _message,
        bytes calldata _proof
    )
        external
        whenRecallEnabled
        sameChain(_message.srcChainId)
        diffChain(_message.destChainId)
        whenNotPaused
        nonReentrant
    {
        bytes32 msgHash = hashMessage(_message);
        _checkStatus(msgHash, Status.NEW);

        if (!signalService.isSignalSent(address(this), msgHash)) {
            revert B_MESSAGE_NOT_SENT();
        }

        _checkSignalReceived(
            signalService, signalForFailedMessage(msgHash), _message.destChainId, _proof
        );

        _updateMessageStatus(msgHash, Status.RECALLED);

        // Execute the recall logic based on the contract's support for the
        // IRecallableSender interface
        if (_message.from.supportsInterface(type(IRecallableSender).interfaceId)) {
            _storeContext(msgHash, address(this), _message.srcChainId);

            // Perform recall
            IRecallableSender(_message.from)
            .onMessageRecalled{ value: _message.value }(_message, msgHash);

            // Must reset the context after the message call
            _storeContext(
                bytes32(_PLACEHOLDER), address(uint160(_PLACEHOLDER)), uint64(_PLACEHOLDER)
            );
        } else {
            _message.srcOwner.sendEtherAndVerify(_message.value, _SEND_ETHER_GAS_LIMIT);
        }
    }

    /// @inheritdoc IBridge
    /// @dev For a relayed invocation of a recipient that has code, let g be the message gas
    /// limit minus getMessageMinGasLimit(data.length), floored at zero. When g is nonzero, the
    /// gas reading in _checkInvocationGas must cover g + (g - 1) / 63 plus the CALL overhead
    /// budget.
    /// Estimate the full transaction on the destination fork to include proof verification,
    /// memory expansion, status writes and payouts.
    function processMessage(
        Message calldata _message,
        bytes calldata _proof
    )
        external
        whenNotPaused
        nonReentrant
        returns (Status status_, StatusReason reason_)
    {
        uint256 gasStart = gasleft();

        // same as `sameChain(_message.destChainId)` but without stack-too-deep
        if (_message.destChainId != block.chainid) revert B_INVALID_CHAINID();

        // same as `diffChain(_message.srcChainId)` but without stack-too-deep
        if (_message.srcChainId == 0 || _message.srcChainId == block.chainid) {
            revert B_INVALID_CHAINID();
        }

        ProcessingStats memory stats;
        stats.processedByRelayer = msg.sender != _message.destOwner;

        // If the gas limit is set to zero, only the owner can process the message.
        if (stats.processedByRelayer) {
            if (_message.gasLimit == 0) revert B_PERMISSION_DENIED();
            if (_proof.length > RELAYER_MAX_PROOF_BYTES) revert B_PROOF_TOO_LARGE();
        }

        bytes32 msgHash = hashMessage(_message);

        _checkUnprocessed(_message, msgHash);

        stats.proofSize = uint32(_proof.length);
        _checkSignalReceived(signalService, msgHash, _message.srcChainId, _proof);

        uint256 refundAmount;
        if (_unableToInvokeMessageCall(_message, signalService)) {
            // Handle special addresses and message.data encoded function calldata that don't
            // require or cannot proceed with actual invocation and mark message as DONE
            refundAmount = _message.value;
            status_ = Status.DONE;
            reason_ = StatusReason.INVOCATION_PROHIBITED;
        } else {
            uint256 gasLimit = stats.processedByRelayer ? _invocationGasLimit(_message) : gasleft();

            if (_invokeMessageCall(_message, msgHash, gasLimit, stats.processedByRelayer)) {
                status_ = Status.DONE;
                reason_ = StatusReason.INVOCATION_OK;
            } else {
                status_ = Status.RETRIABLE;
                reason_ = StatusReason.INVOCATION_FAILED;
            }
        }

        // Debit the Ether quota only for funds actually leaving the bridge: the fee is always
        // released here, while the value is released only when the message reaches DONE. When the
        // message stays RETRIABLE, its value remains in the bridge and is debited by retryMessage.
        _consumeEtherQuota(status_ == Status.DONE ? _message.value + _message.fee : _message.fee);

        // Record the outcome before the fee is computed, so the fee measures the portion of
        // this write charged to gasleft(): the bitmap bit, plus a `messageStatus` entry if the
        // message stays RETRIABLE. State gas paid from the reservoir is invisible to this
        // estimate. Payout failure rolls back the write.
        _recordProcessed(_message, msgHash, status_);

        if (_message.fee != 0) {
            refundAmount += _message.fee;

            if (stats.processedByRelayer && _message.gasLimit != 0) {
                unchecked {
                    // The relayer (=message processor) needs to get paid from the fee, and below it
                    // the calculation mechanism of that.
                    // The high level overview is: "gasCharged * block.basefee" with some caveat.
                    // Sometimes over or under estimated and it has different reasons:
                    // - a rational relayer shall simulate transactions off-chain so he/she would
                    // exactly know if the txn is profitable or not.
                    // - need to have a buffer/small revenue to the realyer since it consumes
                    // maintenance and infra costs to operate
                    // Taking into account the encoded message calldata cost, and can count with 16
                    // gas per bytes (vs. checking each and every byte if zero or non-zero)
                    stats.gasUsedInFeeCalc = uint32(
                        GAS_OVERHEAD + gasStart + _messageCalldataCost(_message.data.length)
                            - gasleft()
                    );

                    // Keep this a uint256 local. Multiplying the uint32 stats field by the uint64
                    // `_message.fee` directly would be computed in uint64 and, in this unchecked
                    // block, wrap silently.
                    uint256 gasCharged = stats.gasUsedInFeeCalc;
                    uint256 maxFee = gasCharged * _message.fee / _message.gasLimit;
                    uint256 baseFee = gasCharged * block.basefee;
                    uint256 fee =
                        (baseFee >= maxFee ? maxFee : (maxFee + baseFee) >> 1).min(_message.fee);

                    refundAmount -= fee;
                    msg.sender.sendEtherAndVerify(fee, _SEND_ETHER_GAS_LIMIT);
                }
            }
        }

        _message.destOwner.sendEtherAndVerify(refundAmount, _SEND_ETHER_GAS_LIMIT);

        emit MessageProcessed(msgHash, _message, stats);
    }

    /// @inheritdoc IBridge
    function retryMessage(
        Message calldata _message,
        bool _isLastAttempt
    )
        external
        sameChain(_message.destChainId)
        diffChain(_message.srcChainId)
        whenNotPaused
        nonReentrant
    {
        bytes32 msgHash = hashMessage(_message);
        _checkStatus(msgHash, Status.RETRIABLE);

        bool succeeded;
        if (_unableToInvokeMessageCall(_message, signalService)) {
            succeeded = _message.destOwner.sendEther(_message.value, _SEND_ETHER_GAS_LIMIT, "");
        } else {
            if ((_message.gasLimit == 0 || _isLastAttempt) && msg.sender != _message.destOwner) {
                revert B_PERMISSION_DENIED();
            }

            // Attempt to invoke the messageCall.
            succeeded = _invokeMessageCall(_message, msgHash, gasleft(), false);
        }

        if (succeeded) {
            // The value is released to the recipient only on a successful retry, so debit its
            // quota here. A failed retry leaves the message RETRIABLE/FAILED with the value still
            // in the bridge, consuming no quota.
            _consumeEtherQuota(_message.value);
            _updateMessageStatus(msgHash, Status.DONE);
        } else if (_isLastAttempt && recallEnabled) {
            _updateMessageStatus(msgHash, Status.FAILED);

            signalService.sendSignal(signalForFailedMessage(msgHash));
        } else {
            revert B_RETRY_FAILED();
        }
    }

    /// @inheritdoc IBridge
    function failMessage(Message calldata _message)
        external
        whenRecallEnabled
        sameChain(_message.destChainId)
        diffChain(_message.srcChainId)
        whenNotPaused
        nonReentrant
    {
        if (msg.sender != _message.destOwner) {
            revert B_PERMISSION_DENIED();
        }

        bytes32 msgHash = hashMessage(_message);
        _checkStatus(msgHash, Status.RETRIABLE);

        _updateMessageStatus(msgHash, Status.FAILED);
        signalService.sendSignal(signalForFailedMessage(msgHash));
    }

    /// @notice Checks if a msgHash has failed on its destination chain.
    /// This is the 'readonly' version of proveMessageFailed.
    /// @param _message The message.
    /// @param _proof The merkle inclusion proof.
    /// @return true if the message has failed, false otherwise.
    function isMessageFailed(
        Message calldata _message,
        bytes calldata _proof
    )
        external
        view
        returns (bool)
    {
        if (_message.srcChainId != block.chainid) return false;

        return _isSignalReceived(
            signalService,
            signalForFailedMessage(hashMessage(_message)),
            _message.destChainId,
            _proof
        );
    }

    /// @notice Checks if a msgHash has been received on its source chain.
    /// This is the 'readonly' version of proveMessageReceived.
    /// @param _message The message.
    /// @param _proof The merkle inclusion proof.
    /// @return true if the message has been received, false otherwise.
    function isMessageReceived(
        Message calldata _message,
        bytes calldata _proof
    )
        external
        view
        returns (bool)
    {
        if (_message.destChainId != block.chainid) return false;
        return _isSignalReceived(signalService, hashMessage(_message), _message.srcChainId, _proof);
    }

    /// @inheritdoc IBridge
    function getMessageStatus(Message calldata _message) external view returns (Status status_) {
        status_ = messageStatus[hashMessage(_message)];
        if (
            status_ == Status.NEW && _message.destChainId == block.chainid
                && _isMessageProcessed(_message.srcChainId, _message.id)
        ) {
            status_ = Status.DONE;
        }
    }

    /// @inheritdoc IBridge
    function isMessageSent(Message calldata _message) external view returns (bool) {
        if (_message.srcChainId != block.chainid) return false;
        return signalService.isSignalSent({ _app: address(this), _signal: hashMessage(_message) });
    }

    /// @notice Checks if the destination chain is enabled.
    /// @param _chainId The destination chain ID.
    /// @return enabled_ True if the destination chain is enabled.
    /// @return destBridge_ The bridge of the destination chain.
    function isDestChainEnabled(uint64 _chainId)
        public
        view
        returns (bool enabled_, address destBridge_)
    {
        destBridge_ = resolve(_chainId, LibNames.B_BRIDGE, true);
        enabled_ = destBridge_ != address(0);
    }

    /// @notice Gets the current context.
    /// @inheritdoc IBridge
    function context() external view returns (Context memory ctx_) {
        ctx_ = _loadContext();
        if (ctx_.msgHash == 0 || ctx_.msgHash == bytes32(_PLACEHOLDER)) {
            revert B_INVALID_CONTEXT();
        }
    }

    /// @inheritdoc IBridge
    function hashMessage(Message memory _message) public pure returns (bytes32) {
        /// forge-lint: disable-next-line(asm-keccak256)
        return keccak256(abi.encode("TAIKO_MESSAGE", _message));
    }

    /// @notice Returns a signal representing a failed/recalled message.
    /// @param _msgHash The message hash.
    /// @return The failed representation of it as bytes32.
    function signalForFailedMessage(bytes32 _msgHash) public pure returns (bytes32) {
        return _msgHash ^ bytes32(uint256(Status.FAILED));
    }

    /// @notice Returns the minimal gas limit required for sending a given message.
    /// @param dataLength The length of message.data.
    /// @return The minimal gas limit required for sending this message.
    function getMessageMinGasLimit(uint256 dataLength) public pure returns (uint32) {
        return _messageCalldataCost(dataLength) + GAS_RESERVE;
    }

    /// @dev Authorizes the owner or the designated immutable pauser to pause/unpause.
    function _authorizePause(address, bool) internal view override onlyFromOwnerOr(pauser) { }

    /// @dev Authorizes the owner to upgrade, and only to an implementation that declares that
    /// it keeps the processed-ID record: it must answer `PROCESSED_IDS_VERSION` with a number at
    /// least as high as this one's. The pre-bitmap Bridge has no such function and is refused,
    /// because it would process every bitmap-delivered message a second time.
    /// @param _newImpl The implementation to upgrade to.
    function _authorizeUpgrade(address _newImpl) internal view override onlyOwner {
        try Bridge(payable(_newImpl)).PROCESSED_IDS_VERSION() returns (uint256 version) {
            if (version < PROCESSED_IDS_VERSION) revert B_INVALID_UPGRADE();
        } catch {
            revert B_INVALID_UPGRADE();
        }
    }

    /// @notice Invokes a call message on the Bridge.
    /// @param _message The call message to be invoked.
    /// @param _msgHash The hash of the message.
    /// @param _shouldCheckForwardedGas True to check gasleft is sufficient for target function
    /// invocation.
    /// @return success_ A boolean value indicating whether the message call was successful.
    /// @dev This function updates the context in the state before and after the
    /// message call.
    function _invokeMessageCall(
        Message calldata _message,
        bytes32 _msgHash,
        uint256 _gasLimit,
        bool _shouldCheckForwardedGas
    )
        private
        returns (bool success_)
    {
        assert(_message.from != address(this));

        if (_message.value == 0 && _message.data.length == 0) return true;

        if (_gasLimit == 0) return false;

        _storeContext(_msgHash, _message.from, _message.srcChainId);

        address to = _message.to;
        uint256 value = _message.value;
        bytes memory data = _message.data;
        if (_shouldCheckForwardedGas) {
            _checkInvocationGas(to, value, _gasLimit);
        }

        assembly {
            success_ := call(_gasLimit, to, value, add(data, 0x20), mload(data), 0, 0)
        }
        _storeContext(bytes32(_PLACEHOLDER), address(uint160(_PLACEHOLDER)), uint64(_PLACEHOLDER));
    }

    /// @notice Updates the status of a bridge message.
    /// @dev If the new status is different from the current status in the
    /// mapping, the status is updated and an event is emitted.
    /// @param _msgHash The hash of the message.
    /// @param _status The new status of the message.
    function _updateMessageStatus(bytes32 _msgHash, Status _status) private {
        if (messageStatus[_msgHash] == _status) revert B_INVALID_STATUS();
        messageStatus[_msgHash] = _status;
        emit MessageStatusChanged(_msgHash, _status);
    }

    /// @dev Marks messages `DONE` by hash, whatever their current status.
    /// @param _msgHashes The hashes of the messages to mark. Must not be empty.
    function _markDone(bytes32[] calldata _msgHashes) private {
        if (_msgHashes.length == 0) revert B_INVALID_VALUE();
        for (uint256 i; i < _msgHashes.length; ++i) {
            messageStatus[_msgHashes[i]] = Status.DONE;
            emit MessageStatusChanged(_msgHashes[i], Status.DONE);
        }
    }

    /// @dev Records the outcome of `processMessage`: marks the message ID in the processed-ID
    /// bitmap, and gives the message a `messageStatus` entry only if it is left RETRIABLE.
    /// `retryMessage` and `failMessage` look that entry up by message hash, which is what ties a
    /// retry to the exact message that was proven here.
    /// @param _message The message, already proven to have been sent on its source chain.
    /// @param _msgHash The hash of the message.
    /// @param _status The outcome, DONE or RETRIABLE.
    function _recordProcessed(
        Message calldata _message,
        bytes32 _msgHash,
        Status _status
    )
        private
    {
        uint256 wordIndex = uint256(_message.id) >> 8;
        uint256 mask = uint256(1) << (uint256(_message.id) & 255);
        _processedIds[_message.srcChainId][wordIndex] |= mask;

        if (_status == Status.DONE) {
            emit MessageStatusChanged(_msgHash, _status);
        } else {
            _updateMessageStatus(_msgHash, _status);
        }
    }

    /// @notice Stores the call context in transient storage (EIP-1153).
    /// @param _msgHash The message hash.
    /// @param _from The sender's address.
    /// @param _srcChainId The source chain ID.
    function _storeContext(bytes32 _msgHash, address _from, uint64 _srcChainId) internal {
        assembly {
            tstore(_CTX_SLOT, _msgHash)
            tstore(add(_CTX_SLOT, 1), _from)
            tstore(add(_CTX_SLOT, 2), _srcChainId)
        }
    }

    /// @dev Reverts unless the signal was received. The check is read-only: it does not write the
    /// signal service's received-signal cache. Both callers move the message out of NEW in the
    /// same call and the signal is never verified again after that, so a cache entry would only
    /// create a storage slot that is never read. Whether an empty proof can pass is up to the
    /// signal service: one that keeps a received-signal cache accepts it for a signal cached
    /// beforehand through its own `proveSignalReceived`.
    /// @param _signalService The signal service address.
    /// @param _signal The signal.
    /// @param _chainId The ID of the chain the signal is stored on.
    /// @param _proof The merkle inclusion proof.
    function _checkSignalReceived(
        ISignalService _signalService,
        bytes32 _signal,
        uint64 _chainId,
        bytes calldata _proof
    )
        private
        view
    {
        if (!_isSignalReceived(_signalService, _signal, _chainId, _proof)) {
            revert B_SIGNAL_NOT_RECEIVED();
        }
    }

    /// @dev Consumes a given amount of Ether from the quota manager; reverts if quota is
    /// insufficient. Skips the external call when nothing is released (`_amount == 0`).
    /// @param _amount The amount of Ether to consume.
    function _consumeEtherQuota(uint256 _amount) private {
        if (_amount != 0 && address(quotaManager) != address(0)) {
            quotaManager.consumeQuota(address(0), _amount);
        }
    }

    /// @notice Loads and returns the call context.
    /// @return ctx_ The call context.
    function _loadContext() internal view returns (Context memory) {
        bytes32 msgHash;
        address from;
        uint64 srcChainId;
        assembly {
            msgHash := tload(_CTX_SLOT)
            from := tload(add(_CTX_SLOT, 1))
            srcChainId := tload(add(_CTX_SLOT, 2))
        }
        return Context(msgHash, from, srcChainId);
    }

    /// @notice Checks if the signal was received, without writing any state.
    /// @dev `verifySignalReceived` returns nothing, so a call that executes no code looks the same
    /// as a successful verification. That is what a proxy or fork router pointed at an address
    /// without code does: every call succeeds with empty return data. The second call below is a
    /// control for that case. No signal can come from the zero address and every real signal
    /// service rejects one, so if the control succeeds the signal service is not verifying
    /// anything and the first answer is not trusted.
    /// @param _signalService The signal service address.
    /// @param _signal The signal.
    /// @param _chainId The ID of the chain the signal is stored on.
    /// @param _proof The merkle inclusion proof.
    /// @return true if the message was received.
    function _isSignalReceived(
        ISignalService _signalService,
        bytes32 _signal,
        uint64 _chainId,
        bytes calldata _proof
    )
        private
        view
        returns (bool)
    {
        try _signalService.verifySignalReceived(
            _chainId, resolve(_chainId, LibNames.B_BRIDGE, false), _signal, _proof
        ) { }
        catch {
            return false;
        }

        try _signalService.verifySignalReceived(_chainId, address(0), _signal, "") {
            return false;
        } catch {
            return true;
        }
    }

    function _checkStatus(bytes32 _msgHash, Status _expectedStatus) private view {
        if (messageStatus[_msgHash] != _expectedStatus) revert B_INVALID_STATUS();
    }

    /// @dev Reverts unless `processMessage` has never handled the message: its ID must be unmarked
    /// in the processed-ID bitmap and its hash must have no `messageStatus` entry.
    /// @param _message The message.
    /// @param _msgHash The hash of the message.
    function _checkUnprocessed(Message calldata _message, bytes32 _msgHash) private view {
        if (_isMessageProcessed(_message.srcChainId, _message.id)) revert B_INVALID_STATUS();

        // Legacy status check. A message processed before the bitmap existed is recorded in
        // `messageStatus` only, and so is a hash that `init3`, `invalidateMessages` or
        // `clearProcessedIds` marked DONE.
        // Their signals stay provable forever, so this check cannot expire with time.
        //
        // NOTE: a later code update can expire this check, and save its cold storage read on
        // every claim, by skipping it from a fixed message ID on. That ID must be at least the
        // source chain's `nextMessageId` at the moment this implementation became active on this
        // chain, or the highest such value if the bridge accepts more than one source chain. It
        // must also be above the ID of every message that one of those three functions marked
        // and whose forged proof could still verify. The bound is only known after activation,
        // which is why this implementation takes no such value.
        _checkStatus(_msgHash, Status.NEW);
    }

    /// @dev Returns whether the processed-ID bitmap has the message ID marked.
    /// @param _srcChainId The source chain ID of the message.
    /// @param _id The message ID.
    /// @return True if `processMessage` has handled a message with this ID from this chain.
    function _isMessageProcessed(uint64 _srcChainId, uint64 _id) private view returns (bool) {
        uint256 bits = _processedIds[_srcChainId][uint256(_id) >> 8];
        return (bits >> (uint256(_id) & 255)) & 1 == 1;
    }

    function _unableToInvokeMessageCall(
        Message calldata _message,
        ISignalService _signalService
    )
        private
        view
        returns (bool)
    {
        if (_message.to == address(0)) return true;
        if (_message.to == address(this)) return true;
        if (_message.to == address(_signalService)) return true;

        return _message.data.length >= 4
            && bytes4(_message.data) != IMessageInvocable.onMessageInvocation.selector;
    }

    function _invocationGasLimit(Message calldata _message) private pure returns (uint256) {
        uint256 minGasRequired = getMessageMinGasLimit(_message.data.length);
        unchecked {
            return minGasRequired.max(_message.gasLimit) - minGasRequired;
        }
    }

    function _messageCalldataCost(uint256 dataLength) private pure returns (uint32) {
        // The abi encoding of A = (Message calldata msg) is 10 * 32 bytes
        // + 32 bytes (A is a dynamic tuple, offset to first elements)
        // + 32 bytes (offset to last bytes element of Message)
        // + 32 bytes (padded encoding of length of Message.data + dataLength
        //   (padded to 32 // bytes) = 13 * 32 + ((dataLength + 31) / 32 * 32).
        // Non-zero calldata cost per byte is 16. Calldata-dominated transactions can pay up to
        // 40 gas per non-zero byte under the EIP-7623 floor. This estimate deliberately ignores
        // the floor: processMessage transactions are usually execution-heavy, and an on-chain
        // floor term would have to be derived from msg.data, which a contract relayer can pad
        // almost for free to inflate its fee. Recalibrate the additive constants from
        // MessageProcessed production stats instead.
        unchecked {
            return uint32(((dataLength + 31) / 32 * 32 + 416) << 4);
        }
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Checks the EIP-150 forwarding cap before CALL. The input is already in memory
    /// and CALL has no output buffer, so the instruction only needs account and value costs.
    /// @param _to The CALL target.
    /// @param _value The Ether value sent with the CALL.
    /// @param _gas The gas the CALL must be able to forward.
    function _checkInvocationGas(address _to, uint256 _value, uint256 _gas) private view {
        // A target without code executes nothing, so the gas forwarded to it cannot matter.
        // Precompiles have no code but do execute, so they stay under the check.
        if (_to.code.length == 0 && uint160(_to) > 0xffff) return;

        // Reserve 1,000 gas for instructions between GAS and CALL. Recheck the allowance
        // after compiler changes. Reserve 3,000 for a cold EIP-7702 delegate under EIP-8038.
        uint256 callOverhead = 1000 + 3000;
        if (_value == 0) {
            callOverhead += 100; // The code size read above warmed the target.
        } else {
            // CALL charges the 100 warm access plus EIP-8038's CALL_VALUE (9,000 account
            // write + 2,300 stipend) before applying EIP-150. The callee receives the
            // stipend on top of the gas operand.
            callOverhead += 100 + 9000 + 2300;
            if (_to.codehash == bytes32(0)) {
                // Only an unfunded precompile gets here. EIP-1052 returns zero for a dead
                // account. Budget the full EIP-8037 creation cost (120 bytes at 1,530
                // gas/byte) in case the reservoir is empty. This includes 158,600 gas of
                // extra headroom over Osaka's charge.
                callOverhead += 183_600;
            }
        }

        uint256 available = gasleft();
        if (available < callOverhead) revert B_INSUFFICIENT_INVOCATION_GAS();
        available -= callOverhead;
        // EIP-150 keeps floor(available / 64) in the caller before any value stipend.
        if (available - available / 64 < _gas) revert B_INSUFFICIENT_INVOCATION_GAS();
    }

    function _checkSameChain(uint64 _chainId) internal view {
        if (_chainId != block.chainid) revert B_INVALID_CHAINID();
    }

    function _checkDiffChain(uint64 _chainId) internal view {
        if (_chainId == 0 || _chainId == block.chainid) revert B_INVALID_CHAINID();
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error B_RECALL_DISABLED();
    error B_INSUFFICIENT_INVOCATION_GAS();
    error B_INVALID_CHAINID();
    error B_INVALID_CONTEXT();
    error B_INVALID_FEE();
    error B_INVALID_GAS_LIMIT();
    error B_INVALID_STATUS();
    error B_INVALID_UPGRADE();
    error B_INVALID_VALUE();
    error B_MESSAGE_NOT_SENT();
    error B_PERMISSION_DENIED();
    error B_PROOF_TOO_LARGE();
    error B_RELEASE_EXPIRED();
    error B_RETRY_FAILED();
    error B_SIGNAL_NOT_RECEIVED();
}
