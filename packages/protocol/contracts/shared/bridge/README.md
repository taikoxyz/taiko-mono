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

If user wants to bridge ether, he/she will initiate a bridge transaction with `sendMessage` on the source chain with an [`IBridge.Message`](./IBridge.sol):

- `value` and `fee` must sum to `msg.value`.
- The destination chain's ID (must be enabled via setting `addressResolver` for `${chainID}.bridge`).

Inside the `sendMessage` call, the `msg.value` amount of Ether is kept in the Bridge contract, a `MessageSent` event is emitted for the relayer to pick up, and the hash of the message is sent as a `signal` to the `SignalService` of the srcChain. The `SignalService` stores the `signal` at a slot derived from the srcChain ID, the address of the srcChain bridge and the `signal` itself.

#### Bridging other tokens

If user wants to bridge other tokens (`ERC20`, `ERC1155` or `ERC721`.) he/she will just indirectly initiate a bridge transaction (`sendMessage`) by interacting with the corresponding token vault contracts.

In case of ERC20 the transaction can be initiated by initializing [`ERC20Vault.BridgeTransferOp`](../vault/ERC20Vault.sol) and calling `sendToken`.

In case of `ERC1155` or `ERC721`, the mechanism is the same but the struct is [`BaseNFTVault.BridgeTransferOp`](../vault/BaseNFTVault.sol).

### Process message

If the message's `gasLimit` is 0, only the message's `destOwner` can call `processMessage`. Otherwise, either the user or an off-chain relayer can process the message. Let's explain the next steps in the case of a relayer -- the user will have to do the same steps anyways. In the case of a relayer, the relayer picks up the event and **generates a proof from srcChain** -- this can be obtained with `eth_getProof` on the srcChain `SignalService` contract. This proof is sent along with the signal to `processMessage` on the destChain bridge contract.

The `processMessage` call will first check that the message has not been processed yet, this status is stored in the destination chain's bridge contract state as `messageStatus`. Next, the proof (that the message is indeed sent to the SignalService on the source chain) is checked inside `verifySignalReceived`. The check is read-only: the bridge does not cache the received signal in the SignalService, because the message status already prevents the message from being processed twice. An empty proof is enough if anyone has already proved the `signal` to the SignalService on destChain, which then has it cached. For any other proof, `verifySignalReceived` first checks that the state root in the proof is the one that destChain has saved for the srcChain block named in the proof. `LibTrieProof` then checks that, under that state root, the `SignalService` on srcChain stores the `signal` of the srcChain bridge. This verifies that the message is sent on srcChain.

Etna chains use [`EtnaSignalService`](../signal/EtnaSignalService.sol) instead of `SignalService`. It has no cache and rejects an empty proof, so every message needs a full proof. On an Etna L2, a proof can also name the timestamp of an L2 block. The state root then comes from the EIP-4788 beacon roots contract.

The `processMessage` call will then proceed to invoke the message call, which will actually take the Ether from the destChain bridge and send it to the specified address. If it succeeds, it will mark the message as "DONE" on the destChain bridge state. If it fails, it will mark the message as "RETRIABLE" and the Ether stays in the bridge. Later, anyone can call `retryMessage`, except that only the `destOwner` can do so if the `gasLimit` is 0 or if it is the last attempt (`processMessage` cannot be called again for this message).

Some messages are never invoked: those to the zero address, to the destChain bridge or to its `SignalService`, and those whose `data` has 4 bytes or more and does not start with the selector of `onMessageInvocation`. `processMessage` marks such a message as "DONE" and sends its Ether to the `destOwner`.

One failure is not recorded. If a relayer's call fails while the recipient is one of the token vaults registered in the resolver (`erc20_vault`, `erc721_vault`, `erc1155_vault`) and that vault reports that it is inside one of its own non-reentrant functions (`inNonReentrant()`), `processMessage` reverts with `B_RECIPIENT_LOCKED` and the message stays unprocessed. A failure in that state comes from the vault already running earlier in the same transaction, not from the message, so it is not recorded and no relayer fee is paid for it. No other recipient is asked for its lock, so a failed delivery to any other recipient never reverts for this reason.

A call made directly from an account cannot meet this revert. The vault's lock is transient storage, which is empty at the start of every transaction and of every gas estimation, so the lock can be held only if the caller entered the vault earlier in the same transaction. The relayer and the bridge UI both call `processMessage` directly, so neither their gas estimates nor their transactions can be refused this way. A relayer that calls the bridge through a contract of its own must not enter a vault before it relays: the relayer in this repository does not retry a message whose gas estimate reverts.

Finally, any unused funds are sent back to the user as a refund.

### Failed bridging

Failing and recalling messages are switched off in the deployed bridges (`recallEnabled` is false): `failMessage` and `recallMessage` revert with `B_RECALL_DISABLED`, a failed last-attempt `retryMessage` reverts with `B_RETRY_FAILED`, and a message whose delivery fails stays "RETRIABLE" until a retry succeeds. The path is off because a recall is released by a destination-chain failure proof, which a forged proof could satisfy for a message that was already delivered. An implementation constructed with `recallEnabled = true` restores `recallMessage` for "FAILED" messages.
