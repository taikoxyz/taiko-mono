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

The `processMessage` call will first check that the message has not been processed yet, this status is stored in the destination chain's bridge contract state as `statuses`. Next, the proof (that the message is indeed sent to the SignalService on the source chain) is checked inside `verifySignalReceived`. The check is read-only: the bridge does not cache the received signal in the SignalService, because the message status already prevents the message from being processed twice. The proof demonstrates that the storage on the `Bridge` contract on srcChain contains the `key` with a value of `1`. `LibSecureMerkleTrie` takes the proof, the signal, and the message sender address to check the `key` is set on the srcChain bridge contract state. This verifies that the message is sent on srcChain. Next, `verifySignalReceived` gets the header hash on destChain of the header height specified in the proof. It then checks that this hash is equal to the hash specified in the proof. This will verify that the message is received on destChain.

The `processMessage` call will then proceed to invoke the message call, which will actually take the Ether from the vault and send it to the specified address. If it succeeds, it will mark the message as "DONE" on the srcChain bridge state. If it fails, it will mark the message as "RETRIABLE" and send the Ether back to the vault. Later, `retryMessage` can be called **only** by the user (`processMessage` cannot be called again for this message by the relayer).

One failure is not recorded. If a relayer's call fails while the recipient is one of the token vaults registered in the resolver (`erc20_vault`, `erc721_vault`, `erc1155_vault`) and that vault reports that it is inside one of its own non-reentrant functions (`inNonReentrant()`), `processMessage` reverts with `B_RECIPIENT_LOCKED` and the message stays unprocessed. A failure in that state comes from the vault already running earlier in the same transaction, not from the message, so it is not recorded and no relayer fee is paid for it. No other recipient is asked for its lock, so a failed delivery to any other recipient is always recorded as "RETRIABLE", where anyone can retry it.

A call made directly from an account cannot meet this revert. The vault's lock is transient storage, which is empty at the start of every transaction and of every gas estimation, so the lock can be held only if the caller entered the vault earlier in the same transaction. The relayer and the bridge UI both call `processMessage` directly, so neither their gas estimates nor their transactions can be refused this way. A relayer that calls the bridge through a contract of its own must not enter a vault before it relays: the relayer in this repository does not retry a message whose gas estimate reverts.

Finally, any unused funds are sent back to the user as a refund.

### Failed bridging

Failing and recalling messages are gated by the bridge's immutable `recallEnabled`. While it is false, `failMessage` and `recallMessage` revert with `B_RECALL_DISABLED`, a failed last-attempt `retryMessage` reverts with `B_RETRY_FAILED`, and a message whose delivery fails stays "RETRIABLE" until a retry succeeds. Proposal0025 switched it off in the deployed bridges, because a recall is released by a destination-chain failure proof, which a forged proof could satisfy for a message that was already delivered.

Proposal0030D upgrades both deployed bridges to implementations built from the current `Bridge.sol`, which adds the `B_RECIPIENT_LOCKED` check described above. They are also constructed with `recallEnabled = true`, so that a stuck L2 → L1 TAIKO withdrawal larger than the `QuotaManager`'s TAIKO quota, which can never be delivered, can be failed and recalled. Once Proposal0030D executes, the destination owner can fail a "RETRIABLE" message with `failMessage`, or with a last-attempt `retryMessage` that fails, which marks it "FAILED" and sends a failure signal. Anyone can then call `recallMessage` on the source chain with a proof of that signal, which refunds the source owner and marks the message "RECALLED". A recall needs both bridges enabled. Neither failing nor recalling debits the quota; see `script/layer1/proposals/Proposal0030.md` for what that means for the L1 quota.
