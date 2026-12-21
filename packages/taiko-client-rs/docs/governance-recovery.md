# Governance recovery operations

A recovery has no command of its own. Once `recover` is final on own L1, the operator stops the
old services, sets the old app directory and Comet data aside, and starts `taiko-client abci` on a
fresh app directory. Its [start decision](../README.md#start-decision) authenticates the new
generation on own finalized L1 and the local EL, then publishes the generation's genesis document,
which the Comet launchers install. Nothing in the client starts, stops or signals another service,
or executes the governance transaction.

Use only development chains: the end-to-end fixtures land the dummy `0x00` proof on an explicit
disposable `MockVerifier`, and Raiko2 SGX is the only real proof. ZK proving, Unzen migration,
upgrade activation and verifier-failure rollback are outside this workflow.

## Scope

A recovery starts a new generation from the retained landing at height **c**, executed on L1 at
block **R**. Every node authenticates c and R from its own finalized L1 view (RECOV-8.4-2) and
builds the same genesis (RECOV-8.4-7..9):

- `chain_id` is the full chain ID of the new generation;
- `initial_height = c+1` and `genesis_time = R.timestamp`;
- InitChain returns `app_hash` = appHash of ELHash(c) and the genesis validator state
  (CONS-3.1-8), and the EL state must match c's authenticated hash and state root;
- the validators are the keys of the fallback key list whose hash the new generation record holds,
  each at power 1, obtained by that hash from the node's own L1. The record holds the hash in
  the Inbox's slot 255 when `recover` executes, so these generation keys sign c+1 and c+2 whatever
  list the DAO sets later;
- each block uses the `maxAnchorAge` that `recover` copied from the Inbox implementation's
  immutable to the generation record's fifth word (RECOV-8.4-3). The minimum is 1152 seconds. An
  upgrade that changes this limit must install the new implementation before it calls `recover`
  (START-10-16a).

From c+3 on, each block's signers are decided as in any generation: the L2 staking contract's
candidate when it is usable under the `minTotalStake` its deciding block's anchor proves,
otherwise the fallback key set that anchor names.

The first block uses stock genesis's empty LastBlockID/LastCommit (RECOV-8.4-10).
Every anchor and L1 root the new
generation uses is at or after R (RECOV-8.4-12/13). Validator updates the old generation
returned that had not taken effect are discarded. Votes in different
generations use different signing domains and are not double signs; the new generation keeps
its own HRS state from c+1 (RECOV-8.2-5/6). The app's InitChain repeats every check the start
decision makes, against its own L1 and EL.

The Etna start is written once and never corrected (START-10-5c): a recovery at c = S starts
from S's landing record, which holds the start's hash, and every generation's witness must show
the same configuration hash and generation 0 record as the deployment proof at `L1_0`.

## The governance proposal

The DAO's recovery proposal decides who signs the new generation. It follows one of two
sequences:

- **At least 1/3 of the committee's voting power is offline, or one party holds 1/3 or more of
  it.** The committee is healthy only if the bonds seated in c's L2 state have more than 2/3 of
  their power online and no party at or above 1/3 (RECOV-8.1-7). In one proposal, the DAO calls
  `setMinTotalStake` with `2^256 - 1` and then `recover`. Every anchor of the new generation is
  at or after R, so the fallback key set signs from c+1 on. For offline bonds, use L1 → L2
  governance messages to call `forfeit` only on bonds that still have a balance and have never
  been forfeited. Check the recovered state at execution. Recovery discards penalties above c.

  Track `setMinStake` and `forfeit` authorizations across all governance routes, including
  unsequenced `DelegateController` messages with execution ID zero.
  Before authorizing or sending another `setMinStake`, verify that a finalized L1 landing
  covers the previous update or that it can never execute. Delayed messages, retries and
  replayable calls discarded by recovery remain outstanding (STAKE-4.1-40a).

  Before authorizing, sending or retrying a `minStake` raise or forfeiture, simulate the
  whole batch from the live seats at the latest committed L2 block (STAKE-4.1-40a,
  FORF-4.4-20). Apply each call in execution order to the previous call's result. A bond
  loses its seat if its `effStake` is below the new minimum. Include outstanding
  actions on every route that can release seats. Consider every feasible delivery order,
  including cases where only some independent messages execute.

  For each resulting seat set a full store can observe, check total stake and apply both
  power checks below. A full store can fall between independent messages but never inside
  an atomic batch. If either power check fails or lacks evidence for any outcome, defer
  unless `minTotalStake` is already `2^256 - 1` on L2 and the fallback keys are signing.
  Keep that maximum until RECOV-8-21 permits handover. The ordering and handover
  restrictions still apply.

  For a stuck update, record the authorization, each message hash and its destination status.
  An anchor can make a message deliverable. Confirm the actual `MinStakeUpdated` event in the
  successful staking call. If the change is still intended, fix the failure and retry the
  original message once the checks above pass. For a `RETRIABLE` bridge message that should
  never execute, the destination owner can use `failMessage` only if the deployed bridge
  enables recall. Verify a terminal result against finalized state, with a finalized landing
  for L2 evidence. Check every route and rule out another dispatch under the same authorization.
  If delivery and cancellation are both unavailable, keep updates and handover blocked and
  escalate for a governance repair that permanently disables the authorization. Verify the
  repair before resuming.

  Before scheduling a lower `minTotalStake` and again just before execution, the DAO checks
  all of the following (RECOV-8-21). Keep the maximum if any check fails or lacks evidence.

  - No `forfeit` or `setMinStake` authorization remains outstanding.
  - The latest `lastFullStoreHeight` strictly exceeds the generation's start and the heights
    of all forfeitures and seat releases by `setMinStake`. Check `SeatReleased` events in the
    update transaction. A store precedes transactions in its block. `snapshotHeight` alone
    can advance without a full store.
  - At the latest committed L2 block, read the stored candidate and project a full store from
    that same block's occupied seats. Use each key's current `floor(effStake / vp_unit)`,
    including top-ups since the last store. In each set separately, more than two thirds of
    the power must be online, synced and ready with guarded signers. Each party must control
    less than one third across all its keys. A passing projection cannot replace a fresh store.

  Withhold new `forfeit` and `setMinStake` authorizations and messages from the first successful
  check through the first candidate commit. To abandon the handover, rule out execution of any
  pending reduction and confirm that the maximum threshold is in effect with fallback keys signing.

  A lower threshold can let an old snapshot sign again. Without the override,
  the candidate from c's live seats signs c+3 whenever it is
  usable. The new generation's first block, c+1, has no LastCommit, so its `missBitmap` is 0.
  When that block's block-start call runs the staking contract's code and succeeds, every
  occupied seat's miss count is zero after it (RECOV-8-59). Release for misses then takes
  `missReleaseLimit` further consecutive misses or a penalty that leaves the bond below `minStake`.
  An exit, double-sign slash, forfeiture or `setMinStake` raise above the bond's effective stake
  can release the seat even in c+1 with no misses. If that first block-start call fails,
  or the staking contract's address holds no code, it counts no miss and resets no count, and
  neither does any later block-start call until one runs that code and succeeds: a seat that
  keeps its bond keeps the count that c's L2 state holds, while a seat that a bond takes in a
  transaction before then starts from zero. The first call that does run that code and succeed
  resets an occupied seat's count only if the seat's bit is 0. The fallback key set signs every
  block up to that call's block, so the bit can be set only for the seat of a bond whose key is
  also a fallback key; if that bond has held the seat since c, its count continues from the one
  c's state holds, so it can be penalized or released after fewer further misses.

- **At least 1/3 of the fallback key set is offline while it signs.** The DAO first replaces
  the keys with `setFallbackKeys` and then calls `recover`. The new generation record holds the new
  keys' hash, so the new keys sign c+1 and c+2 and every later block that the fallback key set
  signs.

Before scheduling and executing either proposal, the DAO confirms that the keys slot 255 will
hold when `recover` executes are online: more than 2/3 of them each have a validator instance of
their own, in sync with the chain and with its signer running, and no party holds 1/3 or more of
them.

The genesis document the app publishes ([step 3](#3-start-the-app)) fixes the generation keys
that sign c+1 and c+2: its `validators`, each at power 1. The holder of a generation key runs its
validator on the new generation, which needs more than 2/3 of the generation keys to sign c+1 and
c+2. A validator whose key is not a generation key starts the same way; it signs once its key is
in a later block's signing set.

## Before you start

- Keep usable canonical EL state at c, the block of the retained landing, and the old EL
  ancestry. Keep own-L1 headers back to `L1_0` and the historical `eth_getProof` and
  `debug_getRawHeader` the checks need (SYNC-9-16). The start decision checks that the EL holds
  the settled blocks c − 1 and c and the state at c; it never builds a block. The recovered app's
  InitChain checks them again and waits, with trust closed, while they are missing. Keep
  `--engine.allow-unwind-canonical-header` disabled. The old EL head may stay above c, on the
  superseded generation's blocks, until the recovered app commits its first block through normal
  Engine calls. An EL that holds another block at c, or none, first takes the settled one
  ([Take the settled EL state at c](#take-the-settled-el-state-at-c)).
- Never copy, restore or reset signing state (RECOV-8.2-1..3); only a failover moves the latest
  state, with the old host stopped (signer README, Failover). The signer keeps one HRS state per
  full `chain_id` and never lowers it. A backup can omit signatures already released, so an older
  HRS, FilePV state or domains-log backup must never resume the same validator identity; nothing
  detects such a rollback, because the domains log records chain IDs, never heights. If
  the latest state is lost or uncertain, stop signing and resolve the identity through governance.
  Restoring app, EL or Comet data never authorizes rolling back signer state.
- Keep the registered key, the HRS state directory and the domains log outside every Comet home
  and app store, with the log on another volume than the states. The app never reads them.

## 1. Stop the old services

Stop the old app, the supervisor (signer and Comet), the lander and every restart controller
that could start them again (systemd, Kubernetes, containers). Fencing and failover are
operational practice (RECOV-8.2-6): nothing in the client can stop a process it did not start.

## 2. Set the old stores aside

Move the old app directory and the Comet home's `data/` directory aside, or use new paths, and
keep them untouched as archives. They are never reused: a superseded generation's app directory
keeps its safety latches, and its records must not count for the new generation. Nothing deletes
or moves them for you; an app started on the old directory refuses and exits 1 with these steps.

The new app directory must be absent or empty. The Comet home keeps the node's stock Comet v0.40
`config.toml` and its existing Ed25519 `node_key.json`; P2P identity is separate from the
registered consensus key. A validator's `config.toml` follows the supervisor's rules in the
[README](../README.md): a `unix://` or `noise://` `priv_validator_laddr`, the listed-peer P2P
settings and the stock `adaptive_sync`, `double_sign_check_height` and `block_time_tolerance`
(START-10-6). Unix socket paths must fit 103 bytes: `<home>/run/signer-<16 hex>.sock` for a
validator and `<app dir>/checkpoint-trust.sock`, so choose short paths. The packaged image runs
Comet as `ETNA_COMET_UID=10001`; hand it the home, for example
`chown -R 10001:10001 /var/lib/taiko/comet-g1`.

## 3. Start the app

Start the EL, then the app on the new directory with the same endpoint, `--chain-config`,
`--abci.addr` and `--fee-recipient` flags as before:

```sh
taiko-client abci --data-dir /var/lib/taiko/app-g1 --l1.http http://127.0.0.1:8545 --l2.http http://127.0.0.1:8546 ...
```

Before it opens the ABCI socket, its start decision authenticates the current generation N, c,
R, and the `fallbackKeysHash` and `maxAnchorAge` of the generation record on own finalized L1
(RECOV-8.2-4), obtains the list with that hash, checks the EL blocks c − 1 and c and the state at
c, and builds the generation's genesis document as InitChain verifies it. It then publishes
`/var/lib/taiko/app-g1/comet/genesis.json` and serves. While own finalized L1 lacks the
generation or its inputs, it logs `retrying the start decision` and waits.

The list comes from `getFallbackKeys()` at R. When that call returns another list or fails, as
on an L1 without archive state at R, it comes from the `FallbackKeysUpdated` log with that hash,
found by a scan back from R in queries of at most 10,000 blocks. Each L1 read has the app's
`--l1.timeout` deadline; a read that misses it makes the decision wait and retry.

An EL that holds another block at c than the retained landing, or none, is refused: the app exits
1 naming c and the landing's EL hash at c, and publishes nothing. That is no invalid evidence:
take the settled EL state at c first
([Take the settled EL state at c](#take-the-settled-el-state-at-c)). An EL whose head is above c
on the superseded generation's blocks, with the settled block at c, starts as it is.

Compare the published `genesis.json` (for example its sha256) with the other operators: every
honest node of the generation has the same genesis. Check that its `validators` are the list the
DAO's proposal left in slot 255, its `initial_height` is c+1 and its `genesis_time` R's
timestamp. A later checkpoint never changes the genesis or the recovery start.

## 4. Signer state for the new chain_id

A new generation is a new full `chain_id`, so it gets its own stock HRS state, which starts
empty and signs from c+1 (RECOV-8.2-1/8.2-5). With the old signer stopped, create it with the
same registered key, state directory and domains log as before. Read the chain ID from the
published genesis document, `jq -r .chain_id /var/lib/taiko/app-g1/comet/genesis.json`:

```text
etna-signer init-state \
  --chain-id <chain_id> \
  --priv-key /var/lib/taiko/private/key/registered-key.json \
  --priv-state /var/lib/taiko/private/hrs/<chain_id>.json \
  --domains-log /var/lib/taiko/domains/domains.log

ETNA_COMET_HOME=/var/lib/taiko/comet-g1
ETNA_APP_STORE=/var/lib/taiko/app-g1
ETNA_PRIV_KEY=/var/lib/taiko/private/key/registered-key.json
ETNA_PRIV_STATE_DIR=/var/lib/taiko/private/hrs
ETNA_DOMAINS_LOG=/var/lib/taiko/domains/domains.log
ETNA_CHAIN_ID=<chain_id>
```

`init-state` refuses a chain ID already in the domains log and an existing state file, so it can
never reset a state. It appends the new chain ID to the log only after the new state is durable;
every older chain's state stays in the directory unchanged and is never served again. The
supervisor environment then names the new chain ID; the key, state directory and log stay the
same. Keep the domains log on another volume than the state directory.

If `init-state` was interrupted, rerunning it may refuse an unlogged state file for the new
chain ID. Check that the file equals the stock zero state, remove it and rerun; any other file
needs investigation. The signer answers PubKey and Ping while trust is closed and signs only
once the new app is trusted. See the [signer operations](../tools/etna-signer/README.md#refusal-matrix-and-exit-codes)
for the refusal rules.

## 5. Start the new services

With the app serving (step 3), start (START-10-6):

1. the supervisor with the environment of step 4; it installs the published genesis document in
   the home, refuses one whose chain ID is not `ETNA_CHAIN_ID`, and starts the signer, then Comet;
2. the lander with `--comet.http` at the home's `rpc.laddr`.

The app runs InitChain at c+1, and its checkpoint trust is the ordinary section 9 check.

The lander keeps no state across the recovery: it builds the new generation's first batch from
L1. An old-generation landing still pending either reverts under the new generation or is
replaced at its nonce by the transaction manager.

## A crash inside the first block

A recovery generation with c above 0 starts at `initial_height = c+1`. A crash between CometBFT
saving its first block and saving that block's state stops the stock handshake (CONS-3.1-9).
Never wipe the stores or let the validators propose that height again; follow
[First-block repair](first-block-repair.md).

## Take the settled EL state at c

Honest nodes can hold another block than the one L1 settled at a height at or below c, or no
block there, without any verifier failure (RECOV-8.1-7, RECOV-8.1-8). When more than 1/3 of the
voting power double-signs, L1 can settle the block honest nodes did not commit, and they hold
their own blocks from that height on. A block that only stock CometBFT rejects, such as one whose
header commits another validator state (SYNC-9-5c), stops honest nodes below it. Before
recovery, the settled chain is verified independently from the last settled block honest nodes
executed themselves, by executing the settled blocks up to c from the landings' blobs. Nodes
take the EL state at c from that execution, in place of any blocks of their own that differ.

The start decision on such a node refuses and publishes nothing:

```text
refusing to start: the execution engine does not hold the settled block 0x… at the recovery start 6: restore or roll the EL back to it
```

The hash is c's EL hash in the retained landing, read from your own finalized L1. An EL without
a block at c or c − 1 is refused the same way, naming the block it lacks. Behind a started app,
InitChain treats such an EL as missing data (SYNC-9-7) and keeps trust closed until the EL serves
the settled block at c, its authenticated parent and its state; an EL that rejects that hash, or
accepts it and keeps serving another block at c, contradicts the settled chain: a safety halt.

Take the settled state at c in one of these ways, then start the app again:

- **Replace the EL datadir.** Stop your EL and replace its datadir with a copy of a stopped EL
  datadir from a node whose EL executed the settled chain through c. Copy only from a node you
  trust as you trust your own EL: the start decision and InitChain check that the header at c
  hashes to the landing and that its state is readable, but they do not recompute that state's
  root.
- **Install it with its state root checked.** `etna-el-import install` builds a fresh datadir
  from a stopped EL whose state is exactly at c, and recomputes the state root. It takes c's EL
  hash (`--trusted-el-hash`, the hash the refusal names), the stateRoot of the header with that
  hash (`--trusted-state-root`), the original block-zero hash (`--trusted-genesis-hash`, from
  `etna-el-import chain-identity`), the L2 chain id, the EL runtime genesis JSON and a
  `--manifest` of headers through c with the EL finality fence, from c − 1 or below; whoever
  publishes the stopped EL writes it. These flags check the copy's integrity; the start decision
  authenticates c.

## Full nodes

A full node follows the same steps without step 4. Its template has an empty
`priv_validator_laddr`, and it starts stock Comet through `script/start_etna_full_node.py`
(`ETNA_COMET_HOME=<home>`, `ETNA_APP_STORE=<new app dir>`) instead of the supervisor. Like the
supervisor, the launcher installs the app's published genesis document, checks the executable's
digest against the deployment manifest and deletes the pending-evidence store before every start
(CONS-3.1-1, CONS-3.1-10). It has no registered signing authority; stock Comet creates an unregistered
local FilePV in the new home, which never signs.

## Failures

Once an anchor shows a newer generation (a higher Inbox `recoveryGeneration`), the old generation
can only stop. Its app refuses a proposal carrying that anchor and revokes trust while the process
keeps running. A decided block carrying it, or a startup or signer-session trust check that finds
another generation, is a terminal safety halt with generic fatal evidence in the old app directory
(RECOV-8-14..16). Safety halts need investigation; preserve the fatal evidence, supervisor latches
and signer-unsafe records, every HRS, the domains log with any `<chain_id>.signer-unsafe` marker
beside it, and the WAL.
Run the new generation from fresh stores as above, never by clearing the old ones.

Read trust from the app's `/status` ABCI query, not from the published start or Comet's sync
progress (SYNC-9-15).
