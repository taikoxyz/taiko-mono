# Unzen to Etna handoff

`driver` derives the Unzen chain from its L1 proposals. To move a node to Etna, run `driver` until
its EL holds the last Unzen block S, stop it, and start `abci` on the same EL
([below](#moving-a-node-to-etna)). The standalone lander supports the same nonzero start. Real
proving integration and switch deployment remain separate work.

## Required deployment inputs

Use alethia-reth revision `f022efafb2517716c692f7c052f17d7e30f7d215` or a compatible release.
Unzen uses Osaka and the V2 Engine methods. Etna uses Amsterdam blocks with
`forkchoiceUpdatedV4`, `getPayloadV6` and `newPayloadV5`. The last Unzen block S keeps its original
header. The first Etna block at S + 1 carries the block access list hash and slot number.
Run the EL with exactly the client's
[Etna time](#the-els-etna-time). Existing L2 history and state stay in place.
The Etna L2 SignalService implementation and the EIP-4788/2935 code must already be
present, and so must the `EtnaStaking` proxy at the staking address the configuration hash
commits, holding the built-in implementation, deployed by an ordinary L2 transaction before the
fork. Until the first landing, every EL behind `--l2.http` must serve proofs of S's state
([below](#ss-state-until-the-first-landing)).

The current built-in Etna parameters are devnet-only. Supply the usual devnet `--chain-config`
with the correct Inbox, staking proxy and consensus parameters and an additional table:

```toml
[switch]
unzen_inbox = "0x0000000000000000000000000000000000000001"
fork_timestamp = 1800000000
signal_service_implementation = "0x0000000000000000000000000000000000000002"
staking_implementation = "0x0000000000000000000000000000000000000003"
```

Addresses and timestamp above are placeholders. `unzen_inbox` is the Inbox that `driver` follows
with `--shasta.inbox`; `signal_service_implementation` is the Etna L2 SignalService
implementation, not the proxy, and `staking_implementation` the `EtnaStaking` implementation,
not the proxy. The configuration file does not authenticate S. While S is the latest landing checkpoint, the app
checks the implementation slots of the L2 SignalService proxy and of the `EtnaStaking` proxy in its
own EL's state at S against the two configured addresses, S's header timestamp below the fork
time and its state root against the L1 SignalService checkpoint at S, and that S is the last Unzen
block (SYNC-9-5a). A state the EL cannot serve keeps signing closed; another implementation
halts the app. Before every trust grant, whatever the latest checkpoint, it also reads the switching
EtnaInbox's immutable `etnaForkTime()` by `eth_call` at the hash of the own finalized L1 block
that proved the checkpoint, so `--l1.http` must serve `eth_call` pinned to a block hash. Signing
stays closed if that value is unavailable, and a mismatch with `fork_timestamp` halts the app. A
nonzero S without a `[switch]` table also keeps signing closed, at every checkpoint. Formal network parameters must be compiled into their chain configuration.

### The EL's Etna time

The fork time the client runs with is `fork_timestamp`, or the built-in value on a formal
network. alethia-reth takes its own Etna time from its built-in chainspec or, on a devnet, from
`--devnet-etna-timestamp` (`ALETHIA_RETH_DEVNET_ETNA_TIMESTAMP`), and no RPC reports it, so the
client cannot check it. Run the EL with exactly the client's value. The app's fork-time check
(SYNC-9-5a) sees only the client's value, so a different EL value is not caught there; the EL
fails instead. An earlier EL value applies Etna rules to any Unzen block at or after it, so the driver
cannot derive that block and the EL never reaches S. A later one applies Unzen rules to the
Etna blocks from S+1 until its own time, so the EL rejects or misbuilds them: the node can
neither propose nor accept them, and a decided block its EL rejects stops the app as any
execution engine contradiction does.

### S's state until the first landing

While the Inbox's latest checkpoint is S, the app reads the L2 SignalService and `EtnaStaking`
proxies' implementation slots at S before it trusts the chain (SYNC-9-5a), and the lander proves
both for the first proof (PROOF-6.2-46a). Both use their `--l2.http` endpoint, pinned to S's hash:
the app with `eth_getStorageAt`, the lander with `eth_getProof` (SYNC-9-16). An endpoint without
S's state keeps the app's signing closed and the lander waiting, both retrying. reth answers
historical proofs only within `--rpc.eth-proof-window` blocks of its head, 0 by default, so the
lander's read fails once the L2 head passes S. Until the first landing is final in own L1, keep
S's state in each such EL, and give the lander's a proof window of at least `unsettled_limit` (U)
blocks plus a margin or an archive endpoint. Back-pressure
keeps the head within U blocks of the checkpoint its anchors show, but the head can pass S + U
once the first landing executes, before it is final. After the first landing no node needs S's
state. The lander's endpoint needs a proof window of at least `unsettled_limit` +
`maxBatchBlocks` blocks on every network anyway, for the `EtnaStaking` proofs of each batch (see
the README's lander section).

## Moving a node to Etna

1. Stop the proposer and the `whitelist-preconfirmation-driver` before the proposal cutoff and run
   `driver` on the EL. It derives every accepted proposal and does not stop at the cutoff: with no
   further proposal it keeps following the Unzen Inbox and writes no block.
2. Once own finalized L1 has reached the fork time, read the Unzen Inbox's `getCoreState()` there.
   When its first value, `nextProposalId`, is the third, `lastFinalizedProposalId`, plus one, the
   last value, `lastFinalizedBlockHash`, is S's hash. The EL holds S when it has that block at its
   height. Until both hold, keep `driver` running.

   ```sh
   cast call --rpc-url "$L1_RPC" --block finalized "$UNZEN_INBOX" \
     'getCoreState()((uint48,uint48,uint48,uint48,uint48,bytes32))'
   S=$(cast block --rpc-url "$L2_RPC" "$S_HASH" --field number) # S_HASH: the last value above
   cast block --rpc-url "$L2_RPC" "$S" --field hash             # must print S_HASH
   ```

3. Stop `driver` with SIGTERM and wait for it to exit.
4. Start [`abci`](../README.md#abci) on the same EL with the same `--engine-control-dir` and the
   switching `--chain-config`. Once Etna blocks are on the EL, do not run `driver` on it again: it
   could move the head back to an Unzen block.

`--engine-control-dir` (or `ENGINE_CONTROL_DIR`) holds the lease of the one command that writes to
the EL's Engine: `abci` exits with `component ownership is busy` while `driver` runs. Every command
that controls the EL must share it, including the same mounted directory across containers.
Different paths do not coordinate, and external EL controllers must be stopped separately.

`abci` runs its [start decision](../README.md#start-decision), which waits for the finalized
`setEtnaGenesis` transaction ([below](#writing-the-etna-start)) and publishes the genesis document,
with initial_height=S+1 and the original R0-based state, as `<data-dir>/comet/genesis.json`. It
refuses to start when the EL's head is below S or its block at S is another one; run `driver` again
in that case. Unzen preconf blocks that no proposal included may stay on the EL above S; the first
Etna commit replaces them.

Initialize the Comet home beforehand and start the guarded signer/Comet launcher with
`ETNA_APP_STORE` set to `--data-dir`: it waits for that document and installs it.

## Writing the Etna start

Follow the [switch-day readiness and threshold checks](../../protocol/docs/etna/SWITCH.md#4-switch-day)
before the multisig writes the start. If the DAO defers the committee handover, verify that
`minTotalStake` equals 2\^256 − 1 in finalized L1 state before submitting `setEtnaGenesis(S)`. The
first Etna block can anchor at R₀.

After a deferred handover, use S as the generation start and follow the
[full DAO handover procedure](governance-recovery.md#the-governance-proposal) in RECOV-8-21,
step three, to restore the operating threshold M. Check outstanding messages, store freshness
and both stored and live power before scheduling and just before execution. Keep new
`forfeit` and `setMinStake` messages on hold through the first candidate commit or verified
abandonment.

S is the last Unzen block. On a switching network the EtnaInbox records it once, in the start
write `setEtnaGenesis(uint48 S)`. Only the designated multisig, the EtnaInbox's immutable
`genesisSetter()`, may send it (START-10-5a, LAND-6.1-8a). The multisig supplies only S and is
trusted only for that height; the contract checks everything else and reverts otherwise:

- the sender is `genesisSetter()` (`NotGenesisSetter`);
- the Inbox is initialized and the start is unwritten, and L1 time has reached its
  `etnaForkTime()`;
- the live Unzen Inbox's `proposeCutoff()` is set and reached, so no proposal can follow;
- its `getCoreState()` shows every accepted proposal finalized
  (`nextProposalId == lastFinalizedProposalId + 1`) and a nonzero `lastFinalizedBlockHash`
  (`UnzenTipHashZero`);
- the L1 SignalService holds a checkpoint at S, which an Unzen proof saved, with a nonzero state
  root.

The start takes its hash from the Unzen Inbox's `lastFinalizedBlockHash` and its state root
from the checkpoint at S. The L1 SignalService stores only state roots, so nothing on L1 ties
that hash to the height S. Once the final Unzen proof's L1 block is finalized, the multisig
therefore verifies that S is the number of the L2 block whose hash is `lastFinalizedBlockHash`,
Unzen's finalized tip, and that the checkpoint at S holds that block's state root:

```sh
CORE=$(cast call --rpc-url "$L1_RPC" --block finalized "$UNZEN_INBOX" 'getCoreState()')
cast block --rpc-url "$L2_RPC" "0x${CORE: -64}" --field number # must print S
cast block --rpc-url "$L2_RPC" "$S" --field stateRoot
cast call --rpc-url "$L1_RPC" --block finalized "$L1_SIGNAL_SERVICE" \
  'getStateRoot(uint64)(bytes32)' "$S" # must print the same root
```

The multisig then submits one transaction to `$ETNA_INBOX` with value 0 and the data below, for
a Safe as a transaction its owners sign and execute. On a development L1 whose node holds the
multisig account unlocked, `cast send --from` sends it directly:

```sh
cast calldata 'setEtnaGenesis(uint48)' "$S"
cast send --rpc-url "$L1_RPC" --unlocked --from "$GENESIS_SETTER" \
  "$ETNA_INBOX" 'setEtnaGenesis(uint48)' "$S"
cast call --rpc-url "$L1_RPC" "$ETNA_INBOX" 'landings(uint256)((uint48,uint48,bytes32,bytes32))' "$S"
```

| Failure                                                                                    | Effect                                                                                                                                                                                                                                                                |
| ------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Before the fork time, before the Unzen cutoff, or while an Unzen proposal is not finalized | Reverts. The multisig sends the same S again later.                                                                                                                                                                                                                   |
| Any sender other than the multisig                                                         | Reverts (`NotGenesisSetter`).                                                                                                                                                                                                                                         |
| No checkpoint at S, a zero finalized hash or a zero checkpoint root                        | Reverts. The start remains unset.                                                                                                                                                                                                                                     |
| Another checkpointed height than Unzen's finalized tip                                     | The write succeeds and is final once its block is: `abci` refuses to start because its EL holds another block at that height, the lander refuses S's header, and the guests reject the start. The multisig cannot retry (`StartAlreadyWritten`); escalate to the DAO. |

A second successful write is impossible (`StartAlreadyWritten`), and from the start write on the
Unzen checkpoint forwarder reverts at every height (`ForwardingClosed`). Neither a landing nor
governance recovery changes the start (START-10-5c). Nodes do not trust the transaction or its
sender's height: each binds S to Unzen's finalized tip hash from its own finalized L1 view and
checks its own EL header of S, its number, hash and state root, before it signs (SYNC-9-5a).

## First landing

Run the lander with the same switching chain configuration and public L1/L2 endpoints. A
landing may end at any height above S. Generation 0's generation keys, the CometBFT genesis
validators, sign S + 1 and S + 2; from then on every block H decides the set that signs H + 2
under the staking rules, as on a new network.

If the candidate is usable at S + 1, expect it to sign S + 3. If a handover stalls at H + 2,
the lander can use the signed H + 1 tip commit that CometBFT returns with `canonical: false`.
The commit still has to certify H + 1 with more than 2/3 of the fallback signing power.

The lander reads no Unzen state: the start write already required closed, fully proven Unzen
proposals, so the first landing is built from S like any other once blocks above it are decided.
It checks its EL header of S against the recorded height and hash, so a wrong height stops it as it
stops the nodes.

The first proof request retains and host-verifies EIP-1186 proofs of the L2 SignalService and
`EtnaStaking` proxies' EIP-1967 implementation slots under S's state root (PROOF-6.2-46a), the
latter at the staking address the configuration hash commits, read as
[above](#ss-state-until-the-first-landing). The included DummyProofProvider remains suitable
only for development deployments; a real backend must verify this witness as well as the
remaining private inputs.

At nonzero S, a [start at a landed checkpoint](../README.md#start-decision) authenticates against the fixed
Comet genesis, and `etna-el-import install` uses the original EL block-zero chainspec independently
of the Etna start hash at S.

## Restart behavior

`abci` resumes from its app store. Generation 0 starts at S + 1, so a crash between CometBFT saving
that first block and saving its state stops the stock handshake (CONS-3.1-9). `abci` does not
repair Comet stores or reset signer HRS; `etna-comet-import repair-first-block` installs the
certified block offline (see [First-block repair](first-block-repair.md)).
