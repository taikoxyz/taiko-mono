# Bridging contract flow

## High level overview

There are two parties at play which will interact with the `Bridge` contract, which is deployed on **both** the **source chain (srcChain)** and the **destination chain (destChain)**:

- The initiator of the bridge request (calls `Bridge.sendMessage`).
- The relayer (calls `Bridge.processMessage`).

The initiator will start the request, making it known on the Bridge contract via a signal. The relayer will pick this request up and process it.

## Diving deeper

Let's go deeper into the steps that occur when bridging ETH from srcChain to destChain:

### Send message / Send token

The bridge distinguishes 4 different token types: `Ether`, `ERC20`, `ERC1155`, `ERC721`. Ether is kept in the Bridge contract, and token vaults for ERC20, ERC1155, and ERC721 tokens must be deployed to the source and destination chain,

#### Bridging Ether

If user wants to bridge ether, he/she will initiate a bridge transaction with `sendMessage` on the source chain which includes:

```
    struct Message {
        // Message ID whose value is automatically assigned.
        uint64 id;
        // The max processing fee for the relayer. This fee has 3 parts:
        // - the fee for message calldata.
        // - the minimal fee reserve for general processing, excluding function call.
        // - the invocation fee for the function call.
        // Any unpaid fee will be refunded to the destOwner on the destination chain.
        // Note that fee must be 0 if gasLimit is 0, or large enough to make the invocation fee
        // non-zero.
        uint64 fee;
        // gasLimit that the processMessage call must have.
        uint32 gasLimit;
        // The address, EOA or contract, that interacts with this bridge.
        // The value is automatically assigned.
        address from;
        // Source chain ID whose value is automatically assigned.
        uint64 srcChainId;
        // The owner of the message on the source chain.
        address srcOwner;
        // Destination chain ID where the `to` address lives.
        uint64 destChainId;
        // The owner of the message on the destination chain.
        address destOwner;
        // The destination address on the destination chain.
        address to;
        // value to invoke on the destination chain.
        uint256 value;
        // callData to invoke on the destination chain.
        bytes data;
    }
```

- `value` and `fee` must sum to `msg.value`.
- The destination chain's ID (must be enabled via setting `addressResolver` for `${chainID}.bridge`).

Inside the `sendMessage` call, the `msg.value` amount of Ether is kept in the Bridge contract, then a `signal` is created from the message, and a `key` is stored on the srcChain bridge contract address. The `key` is a hash of the `signal` and the srcChain bridge contract address. The `key` is stored on the `Bridge` contract with a value of `1`, and a `MessageSent` event is emitted for the relayer to pick up.

#### Bridging other tokens

If user wants to bridge other tokens (`ERC20`, `ERC1155` or `ERC721`.) he/she will just indirectly initiate a bridge transaction (`sendMessage`) by interacting with the corresponding token vault contracts.

In case of ERC20 the transaction can be initiated by initializing a struct (below) and calling `sendToken`:

```
  struct BridgeTransferOp {
        uint64 destChainId;
        address destOwner;
        address to;
        uint64 fee;
        address token;
        uint32 gasLimit;
        uint256 amount;
    }
```

In case of `ERC1155` or `ERC721`, the mechanism is the same but struct looks like this:

```
    struct BridgeTransferOp {
        uint64 destChainId;
        address destOwner;
        address to;
        uint64 fee;
        address token;
        uint32 gasLimit;
        uint256[] tokenIds;
        uint256[] amounts;
    }
```

### Process message

If the `processingFee` is set to 0, only the user can call `processMessage`. Otherwise, either the user or an off-chain relayer can process the message. Let's explain the next steps in the case of a relayer -- the user will have to do the same steps anyways. In the case of a relayer, the relayer picks up the event and **generates a proof from srcChain** -- this can be obtained with `eth_getProof` on the srcChain bridge contract. This proof is sent along with the signal to `processMessage` on the destChain bridge contract.

The `processMessage` call will first check that the message has not been processed yet, this record is kept in the destination chain's bridge contract state. It is one bit in a bitmap keyed by source chain and message ID, so most messages reuse an existing storage slot instead of creating one; a message left retriable additionally gets a `messageStatus` entry keyed by its hash, which is what `retryMessage` and `failMessage` act on. A message processed before the bitmap existed has a `messageStatus` entry only, so `processMessage` also requires that entry to be empty. See [Processed-ID bitmap](#processed-id-bitmap) for how to read a message's status and for the rules that come with the bitmap. Next, the proof (that the message is indeed sent to the SignalService on the source chain) is checked inside `verifySignalReceived`. The check is read-only: the bridge does not cache the received signal in the SignalService, because the bridge's own record already prevents the message from being processed twice. The proof demonstrates that the storage on the `Bridge` contract on srcChain contains the `key` with a value of `1`. `LibSecureMerkleTrie` takes the proof, the signal, and the message sender address to check the `key` is set on the srcChain bridge contract state. This verifies that the message is sent on srcChain. Next, `verifySignalReceived` gets the header hash on destChain of the header height specified in the proof. It then checks that this hash is equal to the hash specified in the proof. This will verify that the message is received on destChain.

The `processMessage` call will then proceed to invoke the message call, which will actually take the Ether from the vault and send it to the specified address. If it succeeds, the message is "DONE": its ID is marked in the bitmap and `MessageStatusChanged` is emitted, with no `messageStatus` entry. If it fails, the ID is marked as well and the message is recorded as "RETRIABLE" in `messageStatus`, with the Ether sent back to the vault. Later, `retryMessage` can be called **only** by the user (`processMessage` cannot be called again for this message by the relayer).

Finally, any unused funds are sent back to the user as a refund.

### Processed-ID bitmap

`processMessage` records every received message as one bit, keyed by source chain and message ID. 256 consecutive IDs share a storage word, so 255 of every 256 claims rewrite an existing slot instead of creating one. This matters after Glamsterdam, where creating a slot costs about 110,000 gas and rewriting one about 12,100.

**Reading a message's status.** Call `getMessageStatus(message)`. It returns the status of any message in one call: the `messageStatus` entry if there is one, and otherwise "DONE" if the message is destined for this chain and its ID is marked in the bitmap. The public `messageStatus(msgHash)` getter alone is not enough any more, because it reads "NEW" for a delivered message. A bridge that has not been upgraded yet has no `getMessageStatus` and the call reverts; fall back to `messageStatus(msgHash)` in that case. `getMessageStatus` does not authenticate a message: a "DONE" answer can rest on the source chain, the destination chain and the message ID alone, so ask it about a message taken from the source chain's `MessageSent` event.

**Rules that come with the bitmap.**

- _Clients first._ The relayer and the bridge UI must be released with the status rule above before a bridge is upgraded to this implementation: every relayer processor and indexer, in both directions, and the UI. An older client reads "NEW" for a delivered message and offers to claim it again; the claim reverts, but the user sees a wrong status, and a relayer crawler would queue its whole window again on every pass. For the same reason neither client may be rolled back below that release once a bridge has been upgraded.
- _Upgrade floor._ A message delivered through the bitmap has no `messageStatus` entry, and its signal stays provable forever. An implementation whose `processMessage` does not read the bitmap would process every bitmap-delivered message a second time. Once this implementation is live on a chain, the proxy can therefore not be upgraded, or rolled back, to such an implementation: `_authorizeUpgrade` only accepts an implementation that answers `PROCESSED_IDS_VERSION` with a number at least as high as the current one, which the pre-bitmap Bridge does not. The check is a marker against an accidental rollback, not a proof that the new implementation reads the bitmap. Every later implementation must keep that function and never report less. An emergency rollback to a pre-bitmap implementation is not available.
- _One ID sequence per source chain._ The bitmap relies on a source chain never issuing the same message ID twice. A bridge accepts messages only from the bridge that its resolver registers for the source chain, and that bridge numbers its messages with a counter that never goes back. Registering a different bridge for a source chain, or resetting that counter, would make new messages reuse IDs that are already marked, and `processMessage` would reject them.
- _Legacy status check._ `processMessage` still requires `messageStatus` to be "NEW", because messages processed before the bitmap existed, and hashes marked by `init3`, `invalidateMessages` or `clearProcessedIds`, are recorded there only. The check cannot expire with time. A later code update can skip it from a fixed message ID on: that ID must be at least the source chain's `nextMessageId` at the moment this implementation became active on the destination chain (the highest such value if a bridge accepts several source chains), and above the ID of every hash-marked message whose forged proof could still verify.

**Recovery after a forged proof.** A forged message takes whatever message ID its author chose, and the genuine message that the source chain sends under that ID can then not be processed. `clearProcessedIds` releases such IDs. The owner should:

1. Pause the bridge and close the hole that let the proof verify.
2. Collect every forged message from the `MessageProcessed` events of the forged `processMessage` transactions on this chain. Check each one against the source chain: no `MessageSent` event carries its hash.
3. Call `clearProcessedIds(forgedMessages, expiry)` while the bridge is paused; a direct call to an unpaused bridge reverts. For each message this clears the ID's bit and marks the message's hash "DONE", so the forged message cannot be processed or retried again while the legacy status check is in place. Set `expiry` shortly after the planned execution; the call is refused after it.
4. Verify that a `ProcessedIdCleared` event was emitted and `messageStatus(forgedHash)` is "DONE" for each one, and that `getMessageStatus` returns "NEW" for any genuine message that carries one of the IDs and has not been processed yet, then unpause. A genuine message that already has a `messageStatus` entry, such as one delivered before the bitmap existed, keeps that status.
5. If step 4 finds a forged hash that is not marked "DONE", the release was sent with a message that was not exactly the forged one. Do not pass the forged message to `clearProcessedIds` again: its ID is already released, a genuine message may have taken it since, and a second release would let that genuine message be processed twice. Mark the forged hash with `invalidateMessages` instead. It does not touch the bitmap, and it records the hash as handled, so that a later release with it is refused, including one in a message that is already on its way. For the same reason a hash must not be marked before its ID is released: release first, since `clearProcessedIds` marks the hash itself.
6. Have the relayer look at the genuine messages again. It recorded them as delivered while their IDs were taken, and the source chain does not emit `MessageSent` a second time. Until then their owners can claim them in the bridge UI. A UI tab that was open while an ID was taken keeps showing the transfer as claimed until its transaction list is refreshed.

On a chain where the owner can only act through this bridge and there is no separate pauser, as on L2 with the DelegateController, the steps differ, because a paused bridge cannot deliver the owner's messages, including one that would unpause it:

- Never pause such a bridge in a message of its own. Nothing could unpause it afterwards.
- The owner's recovery message calls `clearProcessedIds` directly, without pausing. The call is accepted from inside a message the bridge is executing, because the reentrancy lock refuses every other message for that time, which is all a pause would add. Rehearse the message on a fork before sending it.
- A recovery message whose release reverts, for example because it lists an ID that nothing has taken, is left "RETRIABLE", and with recall disabled anyone can retry it later. If a genuine message has taken the listed ID by then, the retry releases it and the genuine message can be processed twice. The `expiry` argument bounds this: after it the retry reverts for good. Keep it short, and check every listed ID against the bitmap in the rehearsal. Inside the window, a parked message can be ended by marking its own hash with `invalidateMessages`, or, if it was sent with a non-zero execution ID, by a replacement batch sent with the same execution ID. The failed batch did not consume its ID, so a batch with the next ID would be refused and left retriable itself; check the controller's `lastExecutionId` after the replacement has run.
- A forged message can also have taken the ID that the recovery message itself receives on the source chain. The recovery message is then rejected like any other, and has to be sent again under a new ID. An attacker with a working forged proof can take many future IDs this way, so close the hole first; until the source counter has passed the IDs taken, every message from that source chain is affected.

`clearProcessedIds` accepts each forged message once. A second call with the same message reverts, because by then the genuine message may have been processed under that ID, and clearing the bit again would let it be processed a second time.

Two cautions remain, because the bitmap does not record which message took an ID and `clearProcessedIds` cannot check that the message passed to it is the one that did. Releasing an ID that a genuine message took would let that message be processed a second time. And a message passed to `clearProcessedIds` can never be processed afterwards, so never pass a genuine message: that would block the genuine message for good and leave the forged one unmarked with its ID released, free to be processed again. The relayer and the UI derive a delivered status from the bit, so a genuine message whose ID was taken shows as delivered until the ID is released.

### Failed bridging

Failing and recalling messages are switched off in the deployed bridges (`recallEnabled` is false): `failMessage` and `recallMessage` revert with `B_RECALL_DISABLED`, a failed last-attempt `retryMessage` reverts with `B_RETRY_FAILED`, and a message whose delivery fails stays "RETRIABLE" until a retry succeeds. The path is off because a recall is released by a destination-chain failure proof, which a forged proof could satisfy for a message that was already delivered. An implementation constructed with `recallEnabled = true` restores `recallMessage` for "FAILED" messages.
