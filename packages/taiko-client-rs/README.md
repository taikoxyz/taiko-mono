# taiko-client-rs

The Rust Unzen derivation driver and consensus-side node of the Taiko Etna PoS chain, supporting fresh genesis and explicit
L1-authenticated governance recovery from a retained local EL block. Stock CometBFT orders and finalizes
blocks; the `taiko-client abci` ABCI++ application builds and validates them and drives
alethia-reth through the Engine API. The independent `taiko-client lander` publishes decided batches to L1.

The protocol rules are specified in the
[Etna PoS + ZK design specification](../protocol/docs/etna/README.md);
"spec section N" below refers to it. This README covers building, running and operating the
client, and names the spec section where an operator needs a rule.

Mainnet and Hoodi run the Unzen `driver` from `main` builds. This revision keeps the `driver` and
the `whitelist-preconfirmation-driver` and removes only the `proposer` command. A node moves from
`driver` to `abci` by hand ([Unzen to Etna handoff](docs/unzen-etna-handoff.md)). The
`codex/taiko-client-rs-2.3.x` branch keeps `proposer`. Release its fixes with manual
`taiko-alethia-client-rs-v2.3.x` tags, which publish to the existing `taiko-client-rs` image
repository; Release Please targets `main` only.

## Architecture

Every validator and every full node runs the three processes below. `etna-comet start` launches
CometBFT. A validator's CometBFT signs with its own stock FilePV, and it gets the key only once the
app trusts the chain (see [Run a validator](#run-a-validator)).

```
             CometBFT v0.40.x (stock, own process)
                  │  ABCI socket (proxy_app, default tcp://127.0.0.1:26658)
                  ▼
      taiko-client abci  ── Engine API (JWT) + eth RPC ──▶  alethia-reth
          │     │
          │     └── own L1 execution node: headers, eth_getProof, eth_getLogs, `finalized`
          └── --data-dir: state/<height>
```

- **CometBFT** runs consensus among the current signing set (native secp256k1eth keys: the members
  of the L2 `EtnaStaking` candidate snapshot at their stake-derived power, or the DAO's fallback
  keys at power 1) and keeps the block store. Its mempool is disabled (`mempool.type = "nop"`): user
  transactions travel over the execution layer's devp2p, and the proposer's alethia-reth picks
  them from its own txpool.
- **`taiko-client abci`** wraps an execution block and its optional anchor witness in a CometBFT
  block. The witness contains the L1 header and EIP-1186 proofs of six Inbox slots. Validators
  check that the anchor is canonical and final on their own L1 node. Replay may need to fetch
  a missing fallback key list or confirm a previously unseen anchor. After executing each block H,
  `FinalizeBlock` decides the set that signs H + 2, from the `EtnaStaking` candidate snapshot in
  H's post-state, which it reads from alethia-reth, or else from the fallback key list H's anchor
  proves, and hands CometBFT the difference to the set that signs H + 1 as validator updates (spec
  section 4.3, Committee derivation). Its state is persisted atomically at every `Commit`.
- **alethia-reth** executes Etna blocks under the Amsterdam EVM rules of Glamsterdam. It gives
  `EtnaStaking.onBlockStart` 40,000,000 gas outside the block gas budget at the start of each
  non-genesis block. Header `gasUsed` is the larger of the block's execution and state gas
  totals (EIP-8037). Execution gas includes the calldata floor and ignores refunds (EIP-7778).
  Receipts accumulate the gas charged after refunds and the calldata floor.
  The app uses Amsterdam headers and payloads with `engine_forkchoiceUpdatedV4`,
  `engine_getPayloadV6` and `engine_newPayloadV5`. A header's `slotNumber` is its block number,
  and its block access list hash commits the list the EL recorded while executing the block,
  system calls included. Blocks, proposals, stores and blobs carry only the hash. CometBFT height
  equals the EL block number.
  Fresh Etna starts at L2 block 0 with consensus height 1. Recovered generations start consensus
  at retained height c+1.

## Project structure

| Path                   | Description                                                                                     |
| ---------------------- | ----------------------------------------------------------------------------------------------- |
| `bin/client/`          | The `taiko-client` binary (`driver`, `whitelist-preconfirmation-driver`, `abci`, `lander`)      |
| `crates/driver/`       | The Unzen derivation driver behind the `driver` and `whitelist-preconfirmation-driver` commands |
| `crates/bindings/`     | Generated legacy Inbox and Anchor contract bindings                                             |
| `crates/etna-core/`    | Portable Etna consensus primitives shared by nodes and the Raiko2 guests                        |
| `crates/lander/`       | Permissionless batch/blob construction, proof trait and L1 submission                           |
| `crates/abci/`         | The ABCI++ application of the Etna PoS chain                                                    |
| `crates/protocol/`     | Shared helpers: blob coder, mix hash, Etna `extraData`, EIP-4396 base fee                       |
| `crates/rpc/`          | Engine API and JWT helpers                                                                      |
| `crates/test-harness/` | Docker devnet (anvil, alethia-reth, CometBFT)                                                   |
| `docs/`                | Etna handoff and recovery                                                                       |
| `tools/`               | `etna-comet` (the CometBFT launcher and its key commands, in Go)                                |
| `script/`              | Maintenance scripts (artifact generation, launcher build)                                       |
| `tests/`               | The integration test entrypoint and the test JWT secret                                         |

## Fresh deployment

Fresh deployment starts at generation zero; it migrates no earlier state format. Explicit
[governance recovery](docs/governance-recovery.md) authenticates a later generation and
creates fresh app/Comet stores while preserving registered signing authority and old history. It is
aligned with the contracts in `packages/protocol` (the Inbox and the other contract artifacts) and
with the alethia-reth commit `Cargo.toml` pins. Start the EL and verify its block 0 before the Inbox is initialized (spec section
10, Startup and deployment). The lander lands Raiko2 SGX proofs or the dummy `0x00`; no ZK proof or
production proof policy exists yet, so run the client only on development chains.

Run the EL from the published `alethia-reth` image of that revision, which `just test` also runs;
`ALETHIA_RETH_IMAGE` overrides it. When updating the EL revision, also update the image digest in
`tests/entrypoint.sh`, the test harness and `.github/workflows/taiko-client-rs--test.yml`, which
checks the image's revision against `Cargo.toml`. The client requires Rust 1.99.

Validators sign with stock CometBFT v0.40.1 `secp256k1eth` consensus keys; node P2P keys stay
separate Ed25519 identities. The CometBFT chain ID is the 48-byte `etna-` deployment domain of
the genesis document that `abci` publishes.

Never reset signed state or Comet history to force a start. At each `Commit` the app writes its
state to `state/<height>` under the app data directory: a temporary file, an fsync, a rename and an
fsync of the directory. When a commit raises the checkpoint that the committed anchor proves, the
app deletes the states below that checkpoint. Do not delete or edit these files by hand: trust
reads the Comet hash of the checkpoint from its state. Replace a damaged store by starting a fresh
node at a landed checkpoint ([Join at a landed checkpoint](#join-at-a-landed-checkpoint)). Each
state also holds the fallback key lists the node keeps by hash (the committed anchor's and a
recovery start's), the set that signs the height after next (`next_validators`) and where the sets
of the next two heights come from (`signers`).
`fatal-evidence.txt` survives restarts and records the first safety failure, such as an
unknown-execution-state Engine error (`-38100`); repair its cause before restarting. A failed write
of the app store is not a safety failure: the call fails, CometBFT stops, and the block is replayed
when CometBFT starts again. An L1 header shape the node cannot parse makes `ProcessProposal` reject
and `FinalizeBlock` wait, without a safety halt: upgrade the client.

After an EL crash the app resumes at the highest state whose block the EL still holds, and
CometBFT's handshake replays the later blocks from its own store ([Restarts](#restarts)). An EL that
holds none of the retained states syncs to the committed head from its peers or a snapshot. A
recovery or a start at a landed checkpoint uses a fresh app directory; keep older directories under
the existing recovery retention policy.

The `app_hash` after a height is the hash of its EL block (spec CONS-3.1-8). A block whose header
carries another app_hash for its parent stops this node's consensus without a process exit (spec
SYNC-9-5c). CometBFT's refusal names the header's value beside the app's (`wrong Block.Header.AppHash. Expected <app's>, got <header's>`, or
`... does not match AppHash after replay` in the handshake); the app's `block committed` log line for
the height below that header, and the handshake `Info`'s for the head, give its app hash.

The client implements ruleset 0 and authenticates the rules schedule in Inbox slot 260 at
each block's carried or inherited anchor. It selects rules by the block timestamp, refuses
to propose or accept an unsupported ruleset, and waits for upgraded software during replay
(spec section 10.1).

The ABCI app, its [start decision](#start-decision) included, and the standalone lander support
Etna start S = 0 and an authenticated nonzero start after
[the Unzen to Etna handoff](docs/unzen-etna-handoff.md); its
[First landing](docs/unzen-etna-handoff.md#first-landing) section covers the first batch above S.

## Prerequisites

- Rust toolchain (1.99 or later)
- [Just](https://github.com/casey/just) and [cargo-nextest](https://nexte.st) 0.9.145 or later
- Python 3 (for `just unit`)
- Docker (for the integration tests)

## Build the source

```sh
cargo build --release
./target/release/taiko-client --help
```

## Subcommands

### `abci`

Serves the ABCI++ application to a CometBFT node.

| Flag                                    | Env                    | Description                                                                    |
| --------------------------------------- | ---------------------- | ------------------------------------------------------------------------------ |
| `--abci.addr`                           | `ABCI_ADDR`            | Socket CometBFT's `proxy_app` connects to (default `tcp://127.0.0.1:26658`)    |
| `--fee-recipient`                       | `ABCI_FEE_RECIPIENT`   | Required explicit local execution beneficiary; receives all base fees and tips |
| `--data-dir`                            | `ABCI_DATA_DIR`        | Directory of the persisted app states (`state/<height>`), required             |
| `--chain-config`                        | `ABCI_CHAIN_CONFIG`    | Optional TOML overriding the built-in chain parameters (devnet only)           |
| `--l1.http`                             | `L1_HTTP`              | The operator's own L1 node, HTTP(S) only, required (see L1 node requirements)  |
| `--l2.http`                             | `L2_HTTP`              | alethia-reth's JSON-RPC endpoint, required                                     |
| `--l2.auth`                             | `L2_AUTH`              | alethia-reth's Engine API endpoint, plain `http` only, required                |
| `--jwt.secret`                          | `JWT_SECRET`           | Engine API JWT secret file, required                                           |
| `--l1.timeout`                          | `ABCI_L1_TIMEOUT`      | Deadline of one L1 read, in seconds (default 3)                                |
| `--engine.timeout`                      | `ABCI_ENGINE_TIMEOUT`  | Deadline of one Engine API or EL RPC call, in seconds (default 5)              |
| `--prepare.timeout`                     | `ABCI_PREPARE_TIMEOUT` | `PrepareProposal` deadline in seconds (default 2), below `timeout_propose`     |
| `--anchor.hold`                         | `ABCI_ANCHOR_HOLD`     | Seconds a new finalized L1 block waits before the proposer anchors to it (12)  |
| `--metrics.enabled` / `.addr` / `.port` | `METRICS_*`            | Prometheus metrics server (default off, `0.0.0.0:9090`)                        |
| `-v`, `--verbosity`                     | `VERBOSITY`            | Log level, 0 = error … 4 = trace (default 2); `RUST_LOG` overrides it          |

The proposer requests one pool build from alethia-reth, with the block number as `slotNumber`
and the block gas limit as `targetGasLimit`. An empty block is valid. The builder limits the
encoded block to 124,000 bytes and the app checks the entire proposal before returning it to
CometBFT. Set the preparation deadline below CometBFT's propose deadline.

The app asks the EL to rebuild each incoming block on its parent with the exact transaction
list. It rejects any difference in the header or transactions. Once they match, it sends the
rebuilt payload, including the block access list, to `newPayloadV5`. Allow time for both the
rebuild and the import within one `--engine.timeout`, even on the proposer.

The four timeouts accept 1 to 3600 seconds. The L2 chain id is read from `--l2.http` and
selects the built-in chain parameters. Only two devnets have Etna PoS parameters so far, both with
U = 151,200: the internal devnet (chain id `167001`, `EtnaStaking` proxy
`0x1670010000000000000000000000000000010003`) and the Hoodi devnet (chain id `167100` on public
Hoodi, `EtnaStaking` proxy `0x1671000000000000000000000000000000010003`), whose Inbox address has to
come from `--chain-config`. On other chains, mainnet and Hoodi included, `abci` refuses to start. The
`--chain-config` TOML uses the snake_case names of `abci::ChainParams` (for example
`unsettled_limit = 3600`, any value from 1 to 262,144); absent keys keep their built-in values;
unknown keys are rejected. `staking` and `block_gas_limit` must equal the values built into the EL.
The required
`--fee-recipient` overrides the local TOML beneficiary. Full uint256 L1 identity is read from
`--l1.http`; an explicit `l1_chain_id` TOML value must match, while an omitted value uses the RPC
identity. L2 IDs are checked without truncation and values above uint64 are explicitly refused.
All nodes must use the same chain parameters: genesis and every restart check them against the
Inbox's configuration hash (slot 252, over the L2 chain id, the `EtnaStaking` proxy and U), and a
built-in staking address that slot 252 does not commit is refused at startup. The Inbox address
is also required in persisted state and checked again on restart. Fresh `InitChain` requires
the exact L1_0 genesis time, canonical representable CometBFT consensus parameters, and an EL
header at the Etna start S whose hash matches the start hash in S's landing record. Recovered
`InitChain` independently
verifies its authenticated c/R start and generation genesis; see the
[recovery runbook](docs/governance-recovery.md).

On a network that switched from Unzen (a nonzero Etna start S and a `[switch]` table), run
alethia-reth with exactly the client's `fork_timestamp`, and give the app an `--l1.http` that
serves `eth_call` pinned to a block hash. Until the first landing is final in own L1,
`--l2.http` must also serve S's state. The handoff runbook describes
[these checks](docs/unzen-etna-handoff.md#required-deployment-inputs) and
[the state they need](docs/unzen-etna-handoff.md#ss-state-until-the-first-landing).

A safety halt (a committed block or the execution engine contradicting the app state) exits the
process with status 2. Investigate before restarting. An expired anchor or back-pressure can
prevent a proposal or cause a validator to reject it. On an EL timeout, a dropped connection
or a `SYNCING` response, `ProcessProposal` and `FinalizeBlock` both wait and retry. The local
CometBFT node cannot process votes or advance rounds until the call returns. At the lowest
undecided height, if waiting validators hold at least a third of that signing set's power,
the others cannot form a new quorum. Earlier votes can still decide the block. A wait in
`FinalizeBlock(H)` starts after H is decided and affects only later sets that include the key.
Query `/status` for the head, generation, the next two signing sets and the current `halt_reason`.

A superseded generation is permanent: the old generation's app refuses and halts as the recovery
runbook's [Failures](docs/governance-recovery.md#failures) section describes. Restart only under
the new generation.

`/status` (field `signers`) and the ABCI query `/signers` report where the sets that sign the
next two heights come from, as `next` and `after`: the source (`candidate` or `fallback`), the
reason the fallback keys sign (`generation_start` for a generation's first two blocks,
`min_total_stake_max`, `stale_snapshot`, `below_min_total_stake` or `invalid_set`), the candidate's
stored total stake (none while `minTotalStake` is 2^256 − 1, which decides without reading it) and the
`minTotalStake` the deciding anchor proves, the candidate's snapshot height or the fallback list's
hash, and the set size. The Prometheus gauges `abci_signing_source{set}` (0 candidate, 1
fallback) and `abci_fallback_reason{set,reason}` (1 for the current reason, all 0 while the
candidate signs) cover both sets; `abci_candidate_total_stake` (base units, 0 at a generation's
start and while `minTotalStake` is 2^256 − 1) and `abci_min_total_stake` (base units, 0 at a
generation's start) follow the `after` set. Alert when the fallback keys sign or the candidate's
total stake approaches `minTotalStake`. The staking contract refreshes the candidate at multiples
of 128 and on each generation's first block. It retries a missed refresh on the next successful
call. An exit in block X affects the first refresh F after X and can switch signers at F + 2.
Each successful call still updates `snapshotHeight`, miss counts and live seats. A failed call at H
leaves the previous height in storage and selects the fallback keys for H + 2.

### `lander`

The permissionless lander reads decided blocks from its own CometBFT node (`/status` and `/block`)
and the checkpoint from its own L1 node, and submits `land(input, leaves, proof)` blob transactions.
It trusts these nodes: it checks only that each block extends the checkpoint by height and parent
hash and that the finalized L1 reference reached the last block's anchor. The proof and the Inbox
verify every batch. Proofs come from Raiko2 SGX ([below](#raiko2-sgx-proofs)) or, without
`--raiko2.url`, from `DummyProofProvider`, which returns exactly `0x00` for a disposable devnet with
an explicitly compatible dummy verifier.

Supply `--l1.http`, `--l2.http`, `--comet.http`, a [signer](#lander-signer), `--min-blocks` and
`--max-blocks`. Landing pays no reward. Each block's beneficiary receives its base fees and tips.

```sh
taiko-client lander --l1.http http://l1-node:8545 \
  --l2.http http://localhost:8545 \
  --comet.http http://localhost:26657 --chain-config ./chain.toml \
  --signing-key ./lander.key \
  --min-blocks 32 --max-blocks 64 --max-batch-wait 300 \
  --raiko2.url http://raiko2:8080 --raiko2.max-blocks 64 \
  --metrics.enabled --metrics.port 9091
```

A landing may end at any height, so a batch holds one or more complete blocks. The lower of
`--max-blocks` and the Inbox's `maxBatchBlocks`, read for each batch, caps it. Each landing carries
at most six blobs, a fixed constant (LAND-6.1 step 5).
A batch starts once `--min-blocks` blocks are decided above the checkpoint, or
`--max-batch-wait` seconds (default 30) after this process first sees a backlog at the current
checkpoint; a restart starts the wait again. The lander refuses to start with a minimum above the
batch cap, which no batch could reach. A batch that fills its blobs lands with fewer blocks.
Batches can cross signing-set changes and switches between the candidate and the fallback keys.

`--chain-config` uses the same authenticated parameters as ABCI. The L1 and L2 chain ids are read
from the endpoints, and an explicit `l1_chain_id` must match. Both must fit in uint64, the type that
the transaction library signs with: the lander cannot read a larger one, and retries.
`--rpc.timeout` and `--proof.timeout` accept
1–3600 seconds and default to 30 and 300 seconds. `--poll.interval` is in milliseconds
(default 1000); it also paces receipt and Raiko2 task polling.

Failed reads retry with bounded backoff. A CometBFT node on another chain, or a decided block that
does not extend the checkpoint, stops the lander.
Logs identify failed endpoints without exposing credentials or upstream response bodies.

The public blob payload carries execution blocks only (spec section 5.2, Blob payload). The
`land` input and statement are spec section 6.1 (land). The lander reads the Inbox's views at one
canonical L1 block hash and stops when the configuration hash is not its own. After proving and
before sending it rechecks the checkpoint frontier and the reference block.

Landings go through the base transaction manager (`base-tx-manager`): it estimates gas, prices a
blob transaction with its blob fee policy, attaches an EIP-7594 sidecar, resubmits with bumped fees
every `--tx.resubmission-timeout` seconds (default 48) and returns the receipt in its first block.
Only fees and the nonce change between resubmissions; the calldata and blobs are the batch's. Each
landing gets a fresh manager, which starts from the account's latest nonce, so a nonce gap left by a
reorg or a send that never reached a mempool cannot outlive one landing. A landing not mined within
`--tx.send-timeout` seconds (default 600) is given up: the lander rechecks the batch and sends it
again.

The lander keeps the batch and its proof in memory: a temporary failure reproves
nothing while the batch still lands. It drops them once the landing is mined; if a reorg drops that
block, the next batch starts from the older checkpoint again and needs a new proof. The lander keeps
no durable state: after a restart it rebuilds the next batch from L1. A landing
still pending from before either lands first, which leaves a batch from the same parent valid (an
overlapping landing), or is replaced at its nonce by a new one that ends above it. If the new batch
ends at or below it, the lander waits for the pending landing and does not raise that landing's fee.

A gas estimate that reverts stops the lander while the batch is still current; one whose checkpoint
moved meanwhile, or whose parent landing a reorg dropped, is rebuilt. Estimation runs on the pending
block, so an `AlreadySettled()` revert is temporary: the batch is kept until the pending landing
that covers it is mined or dropped. A revert whose data the L1 node gives as `0x` is temporary too:
geth, and Reth from v2.10.0, answer so when the account's balance pays for only part of the gas. An
older Reth leaves out the data, and the lander stops. A landing can be mined as a revert after its
estimate passed, because a competing landing, or a reference that crossed the 256-block `BLOCKHASH`
window into EIP-2935, makes it need more gas. It is then sent again with the same proof while the
batch still lands, and rebuilt otherwise.

### Lander signer

The lander needs exactly one signer: a hex key file in `--signing-key`, or an
[op-signer](https://github.com/ethereum-optimism/infra/tree/main/op-signer) that holds the key, for
example in a KMS. For an op-signer, set all five values, as flags or in the environment:

| Flag                | Environment variable     | Value                                                        |
| ------------------- | ------------------------ | ------------------------------------------------------------ |
| `--signer.url`      | `LANDER_SIGNER_URL`      | `https` JSON-RPC endpoint                                    |
| `--signer.address`  | `LANDER_SIGNER_ADDRESS`  | Address of the landing account                               |
| `--signer.tls.ca`   | `LANDER_SIGNER_TLS_CA`   | PEM file with the only CA certificates trusted for op-signer |
| `--signer.tls.cert` | `LANDER_SIGNER_TLS_CERT` | PEM client certificate; its first DNS SAN is the client name |
| `--signer.tls.key`  | `LANDER_SIGNER_TLS_KEY`  | PEM private key of the client certificate                    |

The lander reads the three files again for every call, so you can replace a certificate in place
without a restart. It never sends the blobs to op-signer, and it checks that the returned
transaction is the requested one, signed by `--signer.address`. A call fails after 10 seconds.

In op-signer's `auth` entry for the lander, allow only the Inbox and no ETH, because a landing
transfers none:

```yaml
toAddresses: ["<Inbox address>"]
maxValue: "0x0"
```

At startup the lander calls `health_status`, which does not check that entry, and a TLS file that it
cannot use stops it. Any other signer failure, at startup or later, is retried with the backoff of a
failed read. The lander keeps the batch and its proof meanwhile. The warning in its log names the
cause:

| Text in the warning                                | Cause                                                                              |
| -------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `Connection refused`                               | Nothing listens at `--signer.url`                                                  |
| `invalid peer certificate`                         | op-signer's certificate is not from `--signer.tls.ca`, expired or for another host |
| `received fatal alert` or only `connection closed` | op-signer refused the client certificate                                           |
| `RPC error code -32011`                            | op-signer's policy refused the transaction                                         |
| `RPC error code -32010`                            | op-signer could not sign: its KMS failed or its key is not `--signer.address`      |
| `RPC error code -32000`                            | op-signer has no `auth` entry for the client name                                  |

### Raiko2 SGX proofs

With `--raiko2.url` the lander posts each batch as a compact `raiko2-etna-host-request-v1` job to
the main Raiko2 service (`POST /v4/proof/etna`, `x-api-key` from `--raiko2.api-key` when its ACL
requires one) and polls `GET /v4/tasks/{id}` until the task ends, within `--proof.timeout`. The
job carries the batch's statement, original blobs and digest; Raiko2 fetches every witness and
checks the range natively before the SGX enclave signs it. Reposting the same job reattaches to
its task. Raiko2 limits the blocks it proves in one range through the host's
`[prover.etna].max_blocks` and the SGX backend's
`--etna-max-blocks`, both 64 by default; `--raiko2.max-blocks` (default 64) must be at most the
lower of the two and caps every batch with `--max-blocks` and the Inbox's `maxBatchBlocks`. The
lander does not follow redirects, so `x-api-key` never leaves the configured origin.

The lander lands the completed task's proof as a one-element `ComposeVerifier.SubProof[]` with
`SGX_RETH` (4). L1 checks the proof at gas estimation, so a proof that the Inbox refuses costs no
gas and stops the lander, and so does a job that Raiko2 refuses to accept.

When a task fails with `data.etna.error_code = "resource_limit"`, the lander rebuilds from the
checkpoint with at most half as many blocks and requests a new proof over the new blobs and digest.
The batch already qualified for submission, so a smaller retry can fall below `--min-blocks`.
A new checkpoint or recovery generation restores the configured limits. If a single block
exceeds capacity, the lander stops with a capacity error unless the checkpoint has moved. After any other failure the lander posts the same job again. A
cancelled task stays cancelled, so the lander rebuilds the batch, which becomes a new job once the
finalized reference moves.

Use one active lander per signing account, and keep unpruned Comet blocks above the checkpoint (the
app never asks CometBFT to prune). Governance recovery is covered in the
[recovery runbook](docs/governance-recovery.md#5-start-the-new-services).

### Start decision

Before it opens the ABCI socket, `abci` decides where the node starts, from its app store, its EL
head and own finalized L1 (`crates/abci/src/app/start.rs`), and publishes that start for the Comet
launcher. It first removes an earlier process's publication, so a launcher always waits for this
process's decision. While own finalized L1 lacks what the decision reads (the generation's start,
its landing records, the anchor of the block to start at), it logs `retrying the start decision` and
waits. It also waits while the L1 or the EL does not answer or reports a temporary error. Only the
first requests, for the two chain ids and the EL's Engine API methods, exit 1 on HTTP 401, 403 or
404, because a retry does not fix a wrong secret, key or path. A store or EL that cannot start the
current generation is an operator error: the process prints `refusing to start: <what to do>` and
exits 1, before any ABCI call, without a safety halt or `fatal-evidence.txt`. Nothing is deleted or
moved. Own-L1 or EL data that fails its checks before the app has published the start, such as an
Inbox proof that does not verify against the L1 header, is refused the same way, and the next start
reads it again.

An empty store starts two blocks below the landed checkpoint s that the EL is at, or else below the
latest one. CometBFT's state after a block takes the headers of the next two blocks, and a chain that
halted at s has none above it, so a start at s could not join that chain. The node then syncs s − 1
and s itself and compares its own hashes at s with the landed ones. While the latest checkpoint is at
most two blocks above the generation's start, CometBFT starts from genesis instead.

| Case    | App store                                                   | EL head                                                                                                         | Published start                                   |
| ------- | ----------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------- | ------------------------------------------------- |
| Resume  | the current generation                                      | any                                                                                                             | the stored original genesis document              |
| Landed  | empty                                                       | a checkpoint s more than two blocks above the generation's start, landed on own finalized L1                    | the generation's genesis document, the trust root |
| Genesis | empty, latest checkpoint at most two blocks above the start | the generation's start (S for generation zero, the recovery start c later), or that checkpoint                  | the generation's genesis document                 |
| Refused | a superseded generation                                     | any                                                                                                             | none: exit 1                                      |
| Waiting | empty                                                       | below the latest checkpoint: at most two blocks above the generation's start, or between two landed checkpoints | none yet: the EL syncs to the latest checkpoint   |
| Refused | empty                                                       | any other block, or none                                                                                        | none: exit 1                                      |

- **Landed checkpoint.** The EL head s must be on the settled chain of the current generation that
  own finalized L1 retains: following the parent links of the landing records from the latest
  landing reaches s, and s's EL hash is its record's. The node starts at b = s − 2. The EL also needs
  the state at b, b's Etna `extraData` and anchor must agree with own L1, and its blocks must link by
  parent hash from the header floor up to s: max(start, b − U + 1), lowered to b − 255 and to the
  checkpoint q that b's anchor proves when those are lower. The app installs its own state after b
  from that EL and own L1. The trust root is s with the Comet block hash of its landing record. The
  app publishes it at every start until it commits block b + 1.
- **Genesis document.** A fresh start derives its generation's document from the generation record
  and the start's landing, both proven at own finalized L1.
- **Superseded blocks above the start.** The EL may keep blocks that the start replaced: an older
  generation's above c, or Unzen preconf blocks above S that no proposal included. A head whose
  `extraData` names an older generation or is not Etna's counts as the start, and the generation's
  blocks replace it. Replacing many blocks is slow, so after a recovery
  [unwind them first](docs/governance-recovery.md#3-start-the-app). Any other EL above the start must
  be at a landed checkpoint.
- **Refused.** A store of a superseded generation names the recovery steps: move the app data
  directory and CometBFT's data directory aside, and start again. An EL at another block than the
  start, off the settled chain, without the blocks above the floor or without the state at the height the
  node starts at is refused with the block it lacks.

The publication is the directory `<data-dir>/comet/`, replaced by rename and never changed in
place: `genesis.json`, the stock genesis document exactly as `InitChain` verifies it, and, for a
start below a landed checkpoint only, `bootstrap.json`,
`{"height": s − 2, "app_hash": "<EL block hash there>", "trust_height": s, "trust_hash": "<Comet block hash of s>"}`,
both hashes as 64 upper-case hex characters.

`etna-comet start` reads it from `--app-store` before every Comet start, and waits until it exists.
It installs `genesis.json` as Comet's `genesis_file`. It replaces a different one only while Comet's
`db_dir` holds no `blockstore.db` or `state.db`, as after `etna-comet init`, and refuses to start
otherwise. For a published trust root it gives a Comet home without blocks the state after s − 2
through stock's offline bootstrap, whose light client verifies s from the landed hash, s − 2 back
from it and s − 1 forward from s − 2, whatever the age of these blocks. A home that holds a block is
left as it is. A failure refuses the start, and the next one tries again.
`config.toml` needs `[statesync]` `rpc_servers` (at least two of this chain's). Use only servers that
you run or trust: they supply the validators' proposer priorities, which no block header commits, and
a node with wrong priorities can reject valid proposals. The launcher ignores `trust_period`. Keep
`[statesync]` `enable = false`, as `etna-comet init` writes it: the app offers and accepts no P2P
state-sync snapshot.

#### Join at a landed checkpoint

1. Start alethia-reth with this chain's genesis and at least one peer that holds its blocks. Its
   datadir can be empty. On a network that switched from Unzen, start from a datadir at the switch
   height S or above, because peers need not serve older blocks.
2. Start `abci` with an empty `--data-dir`. It points the EL at the latest landed checkpoint s, and
   the EL fetches the blocks up to s from its peers and executes them.
3. Run `etna-comet start` on an empty CometBFT data directory, with `rpc_servers` that hold
   the blocks s − 2 to s. It block-syncs from s − 1, so its peers must hold the blocks from there on.

The same steps join a chain that has halted, also when s is its last block. A validator's key votes
there again only once the chain has committed the last height it signed.

A node that joins this way holds no older CometBFT blocks. To add another node with the
generation's full history, copy the app and CometBFT data directories of a stopped node that ran from
the generation's start, together with its `config/genesis.json` and its EL's datadir. Never copy its
key or its signing state, and delete `data/cs.wal` from the copy: it names the key but can lack the
lock of the key's last signature.

To save the execution time, start from a copy of the datadir of a stopped EL that you run and trust.
The start decision checks its blocks but not that the copied state is theirs.

The app needs no peer data for its own state. Missing L1 or EL material makes it wait. A
contradiction refuses the start until the app has published it, and halts the app with
`fatal-evidence.txt` after that. A validator joins the same way with its registered or fallback key
and that key's existing signing state. Its CometBFT follows the chain without the key first, so the
holder of the only fallback key can rejoin too.

### Launch acceptance

The launch gate, the `minTotalStake` floor and the staking monitoring duties are in the
[acceptance checklist](../protocol/docs/etna/ACCEPTANCE.md); monitor the signing set and the
candidate's total stake with `/signers` and the signing gauges above.

## Run a validator

The walkthrough assumes the Etna Inbox on L1 is initialized with a fallback key list that holds
the validator's native secp256k1eth consensus key, and that its configuration hash matches the
node's built-in parameters. `InitChain` refuses a genesis that differs from either.

Stock CometBFT signs with one key. A fallback key holder therefore runs one validator instance per
fallback key: CometBFT, the app and alethia-reth, each set up as below. Keep every instance online
and following the chain, also while the candidate set signs. One exit can drop the candidate's total
stake below `minTotalStake` and hand the chain to the fallback key set within a few blocks, and a key
can sign then only if its own instance has caught up. If a third or more of the fallback keys cannot
sign, consensus halts until enough of them return or governance recovery replaces them.

1. **Build the tool.** The image holds `/app/etna-comet`, which contains stock CometBFT v0.40.1. On a
   host with Go 1.27.2, `just comet` writes it to `target/etna-comet/`.

2. **Create the consensus key** of a new validator, outside the CometBFT home and the app store:

   ```sh
   etna-comet keygen --priv-key /private/key/priv_validator_key.json
   etna-comet pop --priv-key /private/key/priv_validator_key.json \
     --owner <owner address> --staking <EtnaStaking proxy> --l2-chain-id 167001
   ```

   Both print public JSON. `pop` signs the registration proof for the L2 `EtnaStaking` contract. A
   fallback key needs no proof: give its public key to the DAO. Never use `keygen` to recover an
   existing validator.

3. **Initialize and configure CometBFT.** Run `etna-comet init --home ./cmt`, then edit
   `./cmt/config/config.toml`:

   ```toml
   proxy_app = "tcp://127.0.0.1:26658"   # taiko-client abci's --abci.addr

   [mempool]
   type = "nop"                          # user transactions travel over the EL's devp2p

   [p2p]
   persistent_peers = "<sentry id>@<host>:26656,…"   # the only nodes this validator dials
   unconditional_peer_ids = "<sentry id>,…"          # the only nodes that may dial it

   [instrumentation]
   prometheus = true                     # serves metrics on :26660
   ```

   A validator that [joins at a landed checkpoint](#join-at-a-landed-checkpoint) also needs
   `[statesync]` `rpc_servers` ([Start decision](#start-decision)).

   Keep every other setting that `etna-comet init` wrote. For a validator, `etna-comet start` sets what
   START-10-6 requires, whatever `config.toml` or a `CMT_*` variable says (`fixValidatorSettings` in
   [`start.go`](tools/etna-comet/start.go)). This includes peer exchange off, no inbound slot for
   unlisted peers and `timeout_commit = "4s"`.

   A validator exchanges P2P messages only with nodes its operator lists, such as its own sentry
   nodes. Stock CometBFT v0.40.1 writes a peer's consensus message to the WAL before it verifies it,
   so unlisted peers could push the WAL past its 1 GiB limit, and a restart at an undecided height
   then skips replay (LIMIT-12-37).

   Keep the node's clock synchronized with NTP, well inside the 60 s block time tolerance
   (CONS-3.4-12). A node whose clock lags that far prevotes nil. Once more than 2/3 of the voting
   power accepts the block anyway, its consensus and block sync stop until it restarts with a correct
   clock.

   `timeout_commit` is also how long CometBFT waits for late precommits before the next height
   starts. A precommit that it processes later counts as a miss. A candidate member that misses
   `missLimit` consecutive blocks this way is penalized like an offline one.

4. **Start alethia-reth** with Etna active and the agreed L2 genesis allocation (devnet example):

   ```sh
   alethia-reth node --chain ./etna-l2-genesis.json --devnet-etna-timestamp 0 \
     --http --http.api eth,net --authrpc.addr 127.0.0.1 --authrpc.jwtsecret ./jwt.hex
   ```

   `etna-l2-genesis.json` must preserve the pinned Alethia devnet genesis fields outside `alloc` and
   `config.chainId` (a chain id other than 167001 needs alethia-reth `284fcd7` or later) and include
   the canonical EIP-4788 beacon-roots and EIP-2935 history-storage predeploy code at their
   protocol addresses. The timestamp override alone does not install these contracts. Build the
   allocation with the Etna genesis builder,
   `packages/protocol/script/layer2/build_etna_genesis.py`, and use the resulting block-0 hash and
   state root when initializing the Inbox. For a chain id other than 167001, first set
   `config.chainId` in the builder's base genesis and remove the accounts at 167001's constant
   addresses.

5. **Start the app**:

   ```sh
   taiko-client abci --l1.http http://l1-node:8545 \
     --l2.http http://localhost:8545 --l2.auth http://localhost:8551 --jwt.secret ./jwt.hex \
     --data-dir ./abci-data --fee-recipient "$L2_FEE_RECIPIENT" --metrics.enabled
   ```

6. **Create the signing state** once per chain ID, for a chain this key never signed. The app
   publishes the genesis document that names the chain:

   ```sh
   etna-comet init-state --sign-state-dir /private/state \
     --chain-id "$(jq -r .chain_id ./abci-data/comet/genesis.json)"
   ```

   The directory holds one stock FilePV state per chain, `<chain_id>.json`. `init-state` never
   replaces a file. Never reset, copy or restore a signing state from a backup: a backup can miss
   signatures that were already sent, and nothing detects that. If a state is lost, that key must not
   sign its chain again.

7. **Start CometBFT**. Run it and the app under a process manager that restarts them after a few
   seconds whatever their exit status, such as the container runtime or systemd with `Restart=always`
   and `RestartSec=5`. CometBFT also exits 0 after the app answers a request with an error:

   ```sh
   etna-comet start --home ./cmt --app-store ./abci-data \
     --priv-key /private/key/priv_validator_key.json --sign-state-dir /private/state
   ```

   A sentry or another full node omits the last two flags. The image's entrypoint is the app, so a
   CometBFT container sets `command: ["/app/etna-comet", "start", …]` and mounts the app's data
   directory, which it only reads.

   A safety halt ends the app with status 2 and needs an investigation before a restart. Under
   systemd, set `RestartPreventExitStatus=2` for the app. A container runtime starts the app again,
   but the app exits each time while `fatal-evidence.txt` exists.

### How `etna-comet start` works

`etna-comet start` runs stock CometBFT v0.40.1 in its own process. Each start does the following, in
order:

- It takes a lock in the CometBFT home and one in the signing state directory, so two CometBFT
  processes on one host cannot share either. Nothing detects the same key on two hosts. Move a key
  only with the old host stopped, together with its latest signing state, and delete the old home's
  data directory.
- It waits for the start that the app published and installs it ([Start decision](#start-decision)).
- It deletes the pending-evidence store, `<db_dir>/evidence.db` (CONS-3.1-10). No block commits
  evidence, so only a restart empties that store under pressure (LIMIT-12-22).
- For a full node, it runs CometBFT with an unregistered local identity.
- For a validator, it first runs CometBFT without the validator key. When the app trusts the chain
  and signing can resume, the process replaces itself and runs CometBFT with the key (SYNC-9-10).

`etna-comet start` also holds one connection of its own to the app. When the app exits, the process
exits with an error at once, so that the process manager starts it again: CometBFT alone can hang when
the app exits during a request. After SIGTERM it exits within 15 seconds, also while the app holds a
request.

When the height H of the key's last signature is still undecided, the key resumes only in the home it
signed with, where stock CometBFT replays its WAL and restores the round and the lock (RECOV-8.2-2).
`start` keeps the key's address in `data/cs.wal/validator-key` to recognize that home. In a new,
wiped or restored home it prints the height and waits until the rest of the network commits H. So
never delete or restore the CometBFT data directory while the chain is halted. After you restore a
copy, delete its `data/cs.wal` before the first start: a copy from just below H still names the key,
but it lacks the lock of H. LIMIT-12-37 lists what stock replay does not cover.

The app looks at its own finalized L1 about once a second. When L1 contradicts the committed chain, or
shows a newer recovery generation, the app stops for safety, and CometBFT stops with it. A restarted
CometBFT waits for the app again, without the key.

Read the app's `/status` through `abci_query` for Etna readiness (SYNC-9-15). CometBFT's
`catching_up=false`, a ready pod and a moving EL head do not establish checkpoint trust. Public
CometBFT and EL RPCs need a gateway of their own if they must withhold output before `ready`.

## Operations

### L1 node requirements

- **HTTP only.** `--l1.http` takes an `http` or `https` JSON-RPC endpoint. WebSocket is not
  supported: alloy's WebSocket client stops reconnecting after a few attempts, so a longer L1
  outage would leave every later L1 read failing until a restart.
- **Every node** reads L1 headers and the `finalized` block from its own L1 node to check that
  anchored L1 headers are canonical and final, and obtains the fallback key lists the anchors
  prove (below).
- **Every node's** L1 node must serve `eth_getProof` (EIP-1186) of the Inbox at its own
  `finalized` block: the checkpoint trust check proves the latest checkpoint and its landing
  record there, and a validator's proposal proves the Inbox when its anchor moves.
- **A node that starts at a landed checkpoint s** also needs `eth_getProof` of the Inbox at the
  anchor block of s − 2, where it starts. A geth full node keeps the state of the last 128 blocks
  (about 26 minutes) by default, and that block is usually older: the start decision then logs
  the failed read and retries until `--l1.http` serves a node with that state. Once the node has
  committed a block above its start, it no longer needs it.
- **Fallback key lists.** Every node (its start decision included)
  obtains each fallback key list that an anchor or a generation record proves by
  its hash (spec SYNC-9-16): first `getFallbackKeys()` by `eth_call` at the anchor's L1 block
  hash, which needs that block's state (a generation record's list is read at the `finalized` block
  until the DAO replaces it, then at the block that wrote the record), and failing that the Inbox's
  `FallbackKeysUpdated` log
  indexed by that hash, scanned backward from the anchor block in `eth_getLogs` queries of at
  most 10,000 blocks. An
  anchor can be up to `maxAnchorAge` old, a recovery's R older, and a list may have been set long
  before either, so the own L1 node must keep the state of those blocks or the Inbox's logs back
  to the list's `setFallbackKeys` call (or the Inbox's initialization). At
  12 s per L1 block a 2 h `maxAnchorAge` is 600 blocks, beyond a geth full node's 128-block state
  window, so an L1 node that keeps only recent state needs the log path. Each read of a list fetch
  has a deadline of at least 30 s (`--l1.timeout` when longer), enough for one 10,000-block query,
  and the L1 HTTP transport allows it. A list the node cannot obtain is a liveness pause (spec
  RECOV-8-4), logged with its cause under the reason `fallback_keys_unavailable`. The app keeps the
  committed anchor's list and a recovery start's list in its state, and fetches a newer list when a
  proposal's anchor first proves its hash, so a decided block finds it at hand.
- Every node reads raw L1 headers with `debug_getRawHeader` for the checkpoint trust check, a
  validator also for the anchor witnesses it proposes. Enable the
  `debug` namespace on the L1 node (e.g. `--http.api eth,debug`). The specification asks it only
  of validators, but without it the app re-encodes the header from `eth_getBlockByNumber`, which
  works only while it knows every header field (it knows those through Amsterdam). After a later
  L1 fork adds one, the trust check waits and proposals fail, with an error naming the unknown
  fields, until the namespace is enabled.

### L1 beacon node requirements

The Unzen driver, behind `driver` and `whitelist-preconfirmation-driver`, reads each proposal's
blobs from the L1 beacon node set by `--l1.beacon`, through
`GET /eth/v1/beacon/blobs/{block_id}?versioned_hashes=...`, and checks every blob against its
versioned hash. On Prysm, use v7.1.8 or later: v6.1.0 to v7.1.7 drop the connection when a
requested blob appears twice in its block
([OffchainLabs/prysm#17199](https://github.com/OffchainLabs/prysm/pull/17199)), and the driver
then needs the blob server set by `--blob.server`.

Since Fulu (PeerDAS), a beacon node keeps only the data columns it custodies, so only a
**supernode** (custodies every column) or a **semi-supernode** (custodies half of them, enough to
reconstruct every blob) can serve full blobs. Point `--l1.beacon` at such a node, or set
`--blob.server` to another blob source: when the beacon node cannot return a blob, the driver asks
the blob server, and without one derivation stalls until the blob is available. Beacon nodes also
prune blobs after 4096 epochs (about 18 days), so syncing older proposals needs `--blob.server` as
well.

### Restarts

- Stop CometBFT first while `taiko-client abci` can still answer in-flight requests, then stop
  the app. Start in the opposite order. CometBFT retries its ABCI dial every 3 s, and the app
  opens its ABCI socket only once alethia-reth serves its committed head (below).
- After an app crash, `etna-comet start` ends CometBFT and exits. Give it at least 20 seconds to stop
  before the process manager kills it. Keep the CometBFT home, the signing state and the app store,
  so that the normal handshake can recover.
- **While a height stays undecided for long, do not restart many validators.** A running validator
  keeps its lock in memory, and a restarted one restores it from the WAL. CometBFT keeps 1 GiB of WAL
  and deletes the oldest files. A validator that restarts after it deleted the start of the height
  loses its lock and can vote for another block (LIMIT-12-37). The WAL still holds the whole height
  if its oldest file, `data/cs.wal/wal.*`, was last written before the time of the last block. After
  that, restart only a validator that no longer works. Keep the voting power of all validators that
  restart in that height well below 1/3, across all operators. A restart of `abci` counts, because
  CometBFT restarts with it.
  If more of them must restart, keep them stopped and use
  [governance recovery](docs/governance-recovery.md) instead. The new generation has its own chain
  ID, so no old lock applies. The recovery discards the blocks above the latest landed checkpoint.
- After an interrupted join at a landed checkpoint, start the pair again: a Comet home without
  blocks is bootstrapped anew ([Start decision](#start-decision)).
- Before it opens its ABCI socket, the app picks the highest state it retains whose block and state
  alethia-reth holds, and `Info` reports that height, so the handshake replays the blocks
  alethia-reth lost (CONS-3.1-9). When alethia-reth holds none of them, the app points it at the
  committed head so that it can sync from its peers, and retries without opening the socket. A
  contradiction (alethia-reth serving another block at a committed height) is a safety halt: the
  app records fatal evidence and exits 2 before CometBFT can connect.
- When alethia-reth loses the committed head while the app runs, the app exits 1 without fatal
  evidence and `etna-comet start` ends with it. Start the pair again.
- Replay and block sync need the own L1 node. For each block the node never judged whose
  envelope carries an anchor witness, `FinalizeBlock` requires the own L1 to have finalized that
  very header (plus the extra finality depth), as `ProcessProposal` does. So the L1 node must
  serve headers by number back to the activation block `L1_0` (no history expiry below it).
- While the own L1 is unreachable or has not finalized the anchor, `FinalizeBlock` waits, logged
  under `method="L1 anchor confirmation"` at WARN (ERROR after a minute); every other request,
  CometBFT's handshake included, queues behind it, so liveness probes on CometBFT's RPC can fire.
- Consecutive reads spanning at least five seconds showing the anchor cannot be on the own L1
  chain (a different block
  at its number, or a number beyond the own finalized block with a timestamp no block there can
  have) are a safety halt labeled `anchor_off_chain`: the node is being fed a forged history, or
  its L1 node is on another network. Point it at a correct L1 node and peers, or restore a
  trusted state.

### Checkpoint trust

The trust rules are spec section 9 (SYNC-9-4 to SYNC-9-16); the anchor rules are CONS-3.3 and
CONS-3.4.

- The app's `/status` reports `trust_phase`: `acquiring` before it has read a checkpoint,
  `catching_up` while its chain does not hold the latest one, and `ready`. Only `ready` means
  trusted. `trust_target` shows the latest known checkpoint and `trust_reason` what the last look
  still waits for. `InitChain`, `Info` and replay continue normally in every phase.
- A trusted node keeps following its own finalized L1 view (SYNC-9-6a). An unavailable read keeps
  the matched result, and the app looks again after 30 s.
- Checkpoint ancestry (CONS-3.4-16): `ProcessProposal` counts a conflict as `checkpoint_conflict` or
  `checkpoint_above_parent` in `abci_process_rejected_total`, logged at ERROR.
- Anchor interval (CONS-3.3-4): a move at a multiple of 64 takes the newest finalized
  block the own L1 first showed at least `--anchor.hold` seconds ago (default 12, one L1 slot)
  and keeps the parent's anchor when there is none, so validators slightly behind do not reject
  the proposal. The hold counts from the first read that showed the block, which every
  node makes about once a second, not from the node's own turn to
  propose. `maxAnchorAge` should cover the interval
  (spec PARAM-11-5, LIMIT-12-34), or anchors move when they age out.
  `abci_l1_finality_lag` routinely reaches several hundred L1 blocks.
- Checkpoint fence: `FinalizeBlock` passes the `lastCheckpoint.hash` proven by the block's
  anchor as forkchoice `finalized`. alethia-reth rejects a head that does not descend from it
  with `-38002` (invalid forkchoice state), and the app stops with a safety halt.
- While untrusted, forkchoice passes `safe = 0`, so a replayed candidate never becomes the EL
  safe head, and still passes the historical checkpoint as `finalized`. Syncing alethia-reth to
  a block the app already persisted (at `InitChain` or at the handshake `Info`) passes 0 for both `safe` and
  `finalized`, because that block passed the fence when it was finalized. Zero does not clear
  tags alethia-reth already holds.

### Execution layer state history

- **Staking reads.** `FinalizeBlock(H)` reads the `EtnaStaking` candidate snapshot
  (`snapshotHeight` and `snapshotTotalStake`, then the 128 seat records when they can matter) from
  H's post-state, after the forkchoice update that makes H the head, unless the `minTotalStake`
  H's anchor proves is 2^256 − 1, which hands H + 2 to the fallback keys whatever that state
  holds. It reads the key-to-seat word of each validator missing from a block's LastCommit from
  the parent's post-state. Each read is one `eth_getStorageAt` batch on alethia-reth's
  `--l2.http` pinned to the exact block hash (`{blockHash, requireCanonical: true}`), never a
  tag, so the EL must serve the state of its head and the block below it. An EL error or an
  unknown block is a liveness pause (`el_state_unavailable`); a malformed reply is a safety halt.
  A staking address that holds no account reads as zero words, so the fallback keys sign.
- Keep the state needed for replay. Leave `--engine.allow-unwind-canonical-header` disabled to
  protect the canonical head.

### Metrics

With the settings above, each process serves Prometheus metrics at `/metrics`: CometBFT on port
26660, the app on 9090 and the lander on 9091.

Alert when a process is down. A safety halt exits the app at once with status 2, so `abci_halted`
cannot show it. These series tell why a running process makes no progress:

- `abci_anchor_age_seconds` is the last block's timestamp minus that of its L1 anchor. A block whose
  age exceeds `abci_max_anchor_age_seconds` is invalid, so alert well before that.
- `etna_comet_validator_key_loaded` is 1 while CometBFT runs with the validator key and 0 while it
  waits without it. A full node does not export it.
- `lander_retries_total{reason}` counts failed attempts. `proof` means that the prover failed or
  missed `--proof.timeout`, `insufficient_funds` that the L1 node refused the landing for lack of
  funds, and `transaction` that the landing could not be signed, reverted or was not confirmed for
  another reason. A low balance can also revert the gas estimate, which counts as `transaction`, or
  stops the lander on a Reth before v2.10.0, so monitor the account's balance too.
- `lander_landings_total{outcome}` counts confirmed landings as `settled` or `reverted`, and
  `lander_l1_fees_eth_total` is the ETH that both paid on L1. Neither covers a landing that is mined
  but that the lander could not confirm before `--tx.send-timeout`.
- `lander_tx_gas_bumps_total` counts the replacements with higher fees that the lander sends every
  `--tx.resubmission-timeout`. It does not count a replacement sent at once because the L1 node
  refused the fees.
- `lander_tx_publish_errors_total` counts sends that got no answer or an RPC error from the L1 node.

## Development

```sh
just fmt        # pinned nightly rustfmt + cargo sort (never call cargo fmt directly)
just fmt-check
just clippy     # doc lints on library code, then every target with -D warnings
just check-features   # the crates that Raiko2 builds, without default features
```

### Tests

- `just unit` runs all unit tests, the Docker-free CLI startup/shutdown process tests
  and etna-core's CometBFT vectors, then the workspace doctests. No Docker needed.
  By default, it runs lander's library test binary in one process to load the KZG trusted setup
  once. With extra arguments, nextest also runs lander's library tests and applies the filters.
- `just test` runs the serial Docker integration scenarios in `crates/abci/tests`,
  `crates/lander/tests`, `crates/test-harness/tests` and `bin/client/tests`. ABCI scenarios cover single validator,
  anchor finality, restart and lost-state replay, back-pressure, generation
  bump and an L1 finality stall that pauses and resumes L2. Lander scenarios cover actual Inbox
  blob transactions, multi-block batching, four native validators, beneficiary fees, dummy
  0x00 landing, validator restart and offline catchup, execution-DA replay, permissionless overlap races,
  verifier rejection, an L1 reference past the BLOCKHASH window, stock CometBFT collection, and
  actual-CLI SIGKILL/SIGTERM restarts; runner unit tests cover minimum and timeout batching,
  competing progress and reverts, and the Raiko2 job and polling checks run
  against a stub service.
  The test-harness devnets plant a `minTotalStake` of 2^256 − 1, and the contract-backed fixtures
  initialize the real Inbox with it, so their generation keys sign every height unless a
  scenario lowers it. The staking scenarios do: they register bonds on the L2 `EtnaStaking`
  predeploy from the harness genesis's premint and cover the candidate taking over, the
  missed-signature penalties and the seat release with the owner's top-up that takes the seat
  again, exits, the maximum `minTotalStake`, both DAO recovery sequences, and landing across a
  switch.
  Each scenario boots its own devnet through the docker CLI (anvil as L1, alethia-reth,
  CometBFT), with phases that need the same history sharing one, so they run one at a time.
  CI runs two lanes in parallel. The `recovery-staking` lane runs
  `taiko-client::governance_recovery` and `abci::staking`. The `other` lane runs all other
  scenarios. Set `TAIKO_CLIENT_RS_TEST_LANE` to one of these names to run one lane locally.
  Extra arguments go to `cargo nextest run`. Use `just test --test staking` for the staking suite.
  Pull requests skip the L1 finality stall. `just test-full` runs every scenario, as CI does
  on main and on manual dispatch.
  `tests/entrypoint.sh` checks Docker, prepares every image and native helper whatever the
  selection, then runs the selected scenarios.
  Override images with `ANVIL_IMAGE`,
  `ALETHIA_RETH_IMAGE` and `LANDER_ANVIL_IMAGE`, or set
  `PULL_POLICY=missing` to reuse local images. `just unit` also verifies the committed contract
  artifact hashes.
  Harness RPC ports bind to host loopback. SIGINT/SIGTERM remove resources owned by the interrupted
  test process; the entrypoint uses the shared `taiko-client-rs.test-run` Docker label to
  remove any leftovers from that run, including lander fixtures. Set `TAIKO_CLIENT_RS_TEST_RUN`
  to a unique identifier when supervising a direct cargo/nextest run and retaining an external
  cleanup fallback for SIGKILL.

- `just verify` is the complete merge gate: the Go launcher tests, the test-script regressions, formatting, strict clippy, the feature check, fast tests, committed
  artifact reproduction and all Docker scenarios (`just test-full`). Smoke is an iteration aid and never replaces this gate.

The Inbox and `EtnaStaking` bindings come straight from their Solidity interfaces. Regenerate the
creation code that the lander tests deploy (`crates/lander/tests/bytecode.json`) from
`packages/protocol` when its inputs change, with `script/gen_lander_artifacts.sh`. The script
installs pnpm dependencies before Foundry, builds the contracts, checks that the committed devnet
genesis runs the same Etna predeploys, and records the Foundry commit. The client's unit tests also read the Etna vectors shared with the contracts
(`testdata/etna_vectors/vectors.json`), which the protocol package generates.

Regenerate the legacy Inbox and Anchor Rust bindings with `script/gen_bindings.sh`.
It uses the workspace's Alloy dependency.
Generated binding sources must not be edited or formatted manually.
`just check-contract-artifacts` (the CI job "Contract Artifacts") regenerates both the Etna artifacts
and legacy bindings and fails unless every generated file equals the committed one. CI runs it on
client changes, not on contract changes, so the next client run catches stale files.
Regenerate the test-only `InboxSetter` artifact with
`script/gen_test_harness_artifacts.sh`; given an alethia-reth checkout at the pinned revision
(`script/gen_test_harness_artifacts.sh /path/to/alethia-reth`), it also
regenerates the harness's devnet genesis: alethia-reth's devnet genesis with the Etna
predeploys laid over it, including the root-only `EtnaSignalService` behind the L2 SignalService
proxy, `EtnaStaking` and bridged TAIKO with a devnet premint. It
verifies compiler settings and source hashes and records
bytecode provenance. Run that generator twice with identical output as well.

## License

See the [LICENSE](../../LICENSE) file for details.
