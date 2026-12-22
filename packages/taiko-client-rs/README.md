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
the `whitelist-preconfirmation-driver`, adds the staged `etna-handoff` command (see
[Unzen to Etna handoff](docs/unzen-etna-handoff.md)) and removes only the `proposer` command. The
`codex/taiko-client-rs-2.3.x` branch keeps `proposer`. Release its fixes with manual
`taiko-alethia-client-rs-v2.3.x` tags, which publish to the existing `taiko-client-rs` image
repository; Release Please targets `main` only.

## Architecture

Every validator and every full node runs the three processes below. A validator also runs
`etna-signer`, the guarded external FilePV signer: it dials CometBFT's `priv_validator_laddr` and
asks the app's private control socket before every signature (see
[Run a validator](#run-a-validator)).

```
             CometBFT v0.40.x (stock, own process)
                  │  ABCI socket (proxy_app, default tcp://127.0.0.1:26658)
                  ▼
      taiko-client abci  ── Engine API (JWT) + eth RPC ──▶  alethia-reth
          │     │
          │     └── own L1 execution node: headers, eth_getProof, eth_getLogs, `finalized`
          └── --data-dir: abci-state.json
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

| Path                   | Description                                                                                                                       |
| ---------------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `bin/client/`          | The `taiko-client` binary (`driver`, `etna-handoff`, `abci`, `abci-genesis`, `lander`)                                            |
| `crates/driver/`       | The Unzen derivation driver behind the `driver` and `etna-handoff` commands                                                       |
| `crates/bindings/`     | Generated legacy Inbox and Anchor contract bindings                                                                               |
| `crates/etna-core/`    | Portable Etna consensus primitives shared by nodes, the lander and the Raiko2 guests                                              |
| `crates/lander/`       | Permissionless batch/blob construction, proof trait and L1 submission                                                             |
| `crates/abci/`         | The ABCI++ application of the Etna PoS chain                                                                                      |
| `crates/protocol/`     | Shared helpers: blob coder, mix hash, Etna `extraData`, EIP-4396 base fee                                                         |
| `crates/rpc/`          | Engine API and JWT helpers                                                                                                        |
| `crates/test-harness/` | Docker devnet (anvil, alethia-reth, CometBFT)                                                                                     |
| `docs/`                | Etna handoff, first-block repair, recovery and conformance                                                                        |
| `tools/`               | `etna-signer` (the guarded signer, supervisor helpers and `etna-comet-import`, in Go) and `etna-el-import` (the EL import helper) |
| `script/`              | Maintenance scripts (artifact generation, signer builds)                                                                          |
| `tests/`               | The integration test entrypoint and the test JWT secret                                                                           |

## Fresh deployment

Fresh deployment starts at generation zero; it migrates no earlier state format. Explicit
[governance recovery](docs/governance-recovery.md) authenticates a later generation and
creates fresh app/Comet stores while preserving registered signing authority and old history. It is
aligned with the contracts in `packages/protocol` (the Inbox and the other contract artifacts) and
with the alethia-reth commit the `Dockerfile` pins. Start the EL and verify its block 0 before the Inbox is initialized (spec section
10, Startup and deployment). The lander lands Raiko2 SGX proofs or the dummy `0x00`; no ZK proof or
production proof policy exists yet, so run the client only on development chains.

The client Dockerfile builds that exact EL source by default, and `just test` builds its
`execution-runtime` target as the local default test image. `ALETHIA_RETH_IMAGE` remains an
explicit override (a Docker build argument or test environment variable); use a binary built
from the same pinned revision. When updating the EL revision, also update the multi-platform
image digest in `.github/workflows/taiko-client-rs--docker.yml` and
`.github/workflows/taiko-client-rs--test.yml`, whose Docker lanes run that published image. Both
workflows check the image's revision against `Cargo.toml`. The client and isolated import helper
require Rust 1.99.

Validators sign with stock CometBFT v0.40.1 `secp256k1eth` consensus keys; node P2P keys stay
separate Ed25519 identities. The CometBFT chain ID is the 48-byte `etna-` deployment domain that
`abci-genesis` writes.

Never reset signed state or Comet history to force a start. The app keeps its per-height records
(`comet-hash-*.log`, `val-updates-*.log`, `val-state-*.log`, `execution-block-*.log`) in the
append-only segment logs `crates/abci/src/store/segments.rs` describes, fsynced on append; commits
delete whole segments below the checkpoint the committed anchor proves. A crash during an append can
leave only a cut or zero-filled last record, which the next append truncates. This assumes a
filesystem that writes an append's data before it updates the file size, the ordered-data guarantee
of ext4's default `data=ordered` mode; verify that the filesystem under the app store gives it.
Without it, as with ext4's `data=writeback`, a crash can leave a last header that reads as damage. A
damaged segment stops the node. Repair it by starting a fresh node at a landed checkpoint
([Join at a landed checkpoint](#join-at-a-landed-checkpoint)); do not delete, truncate or edit these files by hand: without them
trust stays closed. `abci-state.json` also holds
the fallback key lists the node keeps by hash (the committed anchor's and a recovery start's), the
set that signed the head (`parent_signers`; empty right after state sync, which takes it from block
s + 1's LastCommit) and where the sets of the next two heights come from (`signers`).
`fatal-evidence.txt` survives restarts and records the first safety failure, such as an
unknown-execution-state Engine error (`-38100`); repair its cause before restarting. An L1 header
shape the node cannot parse makes `ProcessProposal` reject and `FinalizeBlock` wait, without a
safety halt: upgrade the client.

The app fsyncs a checksummed RLP execution body before acknowledging each finalized block,
then publishes the committed AppState through the existing atomic barrier. After an EL restart,
startup and proposal retries can re-feed a lost suffix from these local bodies without peers.
Recovery authenticates the chain backward from the committed EL hash and replays forward with
bounded memory; it never makes an uncommitted proposal canonical. Keep `execution-block-*.log`
alongside the app data. Bodies are retained from the segment of the checkpoint the committed
anchor proves: an EL that lost blocks below it needs them from peers or a snapshot, since the
local bodies are gone. A fresh recovery or state sync establishes a new boundary in a fresh app
directory; keep older directories under the existing recovery retention policy. Missing or corrupt
auxiliary bodies keep the request pending; missing state at the generation start or at a
state-synced checkpoint must be restored separately.

The `app_hash` is spec CONS-3.1-8 and ENC-A-29b; a block whose app_hash commits another validator
state stops this node's consensus without a process exit (spec SYNC-9-5c). CometBFT's refusal names
the header's AppHash beside the app's (`wrong Block.Header.AppHash. Expected <app's>, got
<header's>`, or `... does not match AppHash after replay` in the handshake); the app's `block
committed` log line for the height below that header, and the handshake `Info`'s for the head, give
its app hash, local EL hash and validator-state hash.

The client implements ruleset 0 and authenticates the rules schedule in Inbox slot 260 at
each block's carried or inherited anchor. It selects rules by the block timestamp, refuses
to propose or accept an unsupported ruleset, and waits for upgraded software during replay
(spec section 10.1).

A validator that upgrades during a pause at an undecided height H first stops on a precommit
(START-10.1-14b), so that the old software's last vote at H is one the upgraded node can confirm
on replay. The signer's side is in
[Stop on a precommit for a planned upgrade](tools/etna-signer/README.md#stop-on-a-precommit-for-a-planned-upgrade).

1. With the supervisor running, and the same environment, run
   `python3 script/etna_validator.py stop-on-precommit` (`--timeout S`, 600 s by default). The
   stop needs the log observer on the running Comet (`log_format = "json"`, below), goleveldb
   stores and a last signature with a replay binding. Without them the command prints
   `etna supervisor: stop-on-precommit refused: <reason>` on stderr, arms nothing, keeps the pair
   running and exits 1; fix the cause and run it again. Armed, the signer closes after its next
   bound precommit, the supervisor stops Comet and then the signer and stays alive
   (`etna_supervisor_stopped_for_upgrade`), and the command prints the outcome, for example
   `{"stopped": true, "height": 1205, "round": 3}`, and exits 0. On its timeout it exits 1 and the
   stop stays armed until the supervisor restarts.
2. Stop the supervisor, install the upgraded app, signer and supervisor, and start them again
   with the same stores, WAL and signer state. Never reset the signer state.
3. On restart the signer confirms the saved precommit before it signs anything higher at H
   ([same-height replay](tools/etna-signer/README.md#same-height-replay)). If it cannot, H stays
   fenced and the validator signs again above H once its node has committed H.

The ABCI app, its [start decision](#start-decision) included, and the standalone lander support
Etna start S = 0 and an authenticated nonzero start after
[the Unzen driver handoff](docs/unzen-etna-handoff.md); its
[First landing](docs/unzen-etna-handoff.md#first-landing) section covers the lander's switch checks.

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
| `--data-dir`                            | `ABCI_DATA_DIR`        | Directory of the persisted app state (`abci-state.json`), required             |
| `--chain-config`                        | `ABCI_CHAIN_CONFIG`    | Optional TOML overriding the built-in chain parameters (devnet only)           |
| `--l1.http`                             | `L1_HTTP`              | The operator's own L1 node, HTTP(S) only, required (see L1 node requirements)  |
| `--l2.http`                             | `L2_HTTP`              | alethia-reth's JSON-RPC endpoint, required                                     |
| `--l2.auth`                             | `L2_AUTH`              | alethia-reth's Engine API endpoint, plain `http` only, required                |
| `--jwt.secret`                          | `JWT_SECRET`           | Engine API JWT secret file, required                                           |
| `--l1.timeout`                          | `ABCI_L1_TIMEOUT`      | Deadline of one L1 read, in seconds (default 3)                                |
| `--engine.timeout`                      | `ABCI_ENGINE_TIMEOUT`  | Deadline of one Engine API or EL RPC call, in seconds (default 5)              |
| `--elsync.timeout`                      | `ABCI_ELSYNC_TIMEOUT`  | Deadline of an EL sync to a trusted head, in seconds (default 600)             |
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
selects the built-in chain parameters. Only the internal devnet (chain id `167001`) has Etna PoS
parameters so far, with the `EtnaStaking` proxy `0x1670010000000000000000000000000000010003` and
U = 151,200; on other chains, mainnet and Hoodi included, `abci` refuses to start. The
`--chain-config` TOML uses the snake_case names of `abci::ChainParams` (for example
`unsettled_limit = 3600`, any value from 1 to 262,144, or `staking`); absent keys keep their
built-in values; unknown keys are rejected. `block_gas_limit` stays fixed by the built-in EL
parameters. The required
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
`--l2.http` must also serve proofs of S's state. The handoff runbook describes
[these checks](docs/unzen-etna-handoff.md#required-deployment-inputs) and
[the proof window they need](docs/unzen-etna-handoff.md#ss-state-until-the-first-landing).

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
`min_total_stake_max`, `stale_snapshot`, `below_min_total_stake`, `invalid_set`, or `state_synced`
for an s + 1 set whose cause a state-synced node cannot know), the candidate's stored total stake
(none while `minTotalStake` is 2^256 − 1, which decides without reading it) and the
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

The permissionless lander collects native Comet blocks/certificates, derives the signing set of
every height under the staking rules as nodes do (the generation keys for a generation's
first two blocks, the sets of p and p + 1 from its Comet node's archived `/validators` checked
against header(p), and each later set from the verified `EtnaStaking` proof of the deciding
block's post-state and its anchor's `minTotalStake` and fallback key list), checks every block's
validator hashes, commit and `missBitmap` against them, checks execution headers, and
submits `land(input, leaves, proof)` blob transactions. Proofs come from Raiko2 SGX
([below](#raiko2-sgx-proofs)) or, without `--raiko2.url`, from `DummyProofProvider`, which
returns exactly `0x00` for a disposable devnet with an explicitly compatible dummy verifier.

Supply `--l1.http`, `--l2.http`, `--comet.http`, a hex key file in `--signing-key` and
`--max-blocks`. Landing pays no reward. Each block's beneficiary receives its base fees and tips.

```sh
taiko-client lander --l1.http http://l1-node:8545 \
  --l2.http http://localhost:8545 \
  --comet.http http://localhost:26657 --chain-config ./chain.toml \
  --signing-key ./lander.key \
  --min-blocks 32 --max-blocks 64 --max-batch-wait 300 \
  --raiko2.url http://raiko2:8080 --raiko2.sgx-verifier "$ETNA_SGX_VERIFIER" \
  --raiko2.max-blocks 64
```

A landing may end at any height, so a batch holds one or more complete blocks. At startup the
lander reads the Inbox's `maxBatchBlocks` and caps every batch at the lower of `--max-blocks`
and `maxBatchBlocks` (logging when the Inbox lowers it). Each landing carries at most six
blobs, a fixed constant (LAND-6.1 step 5).
`--min-blocks` defaults to 1 and `--max-batch-wait` to 30 seconds. The minimum is 1 through
that batch cap: the lander refuses to start with a higher one, which no batch could reach. Wait
expiry or consensus pressure can flush an available complete prefix below it. The wait is kept
in memory from the first backlog this process sees at the current checkpoint; a restart starts
it again. Batches can cross signing-set changes and switches between the candidate and the
fallback keys; batch timing and back-pressure follow spec sections 6.3 (Batches) and 6.4
(Back-pressure).

A batch's JSON-encoded proof request is bounded at 240 MiB: the lander refuses to start with a
batch cap above 2,275 blocks (set `--max-blocks` to at most 2,275 unless the Inbox's
`maxBatchBlocks` already lowers the cap), ends a batch's selection early when the next block's
request bytes (its block and commit protobufs plus 48 KiB of staking reads and lists) would pass
the budget, and refuses, before proving, a larger request.

`--land-to HEIGHT` runs the lander once: it lands at most one batch, from the latest checkpoint p
to HEIGHT, with the same selection and leaves as any batch. It exits 0 once a confirmed landing
ended at HEIGHT on the chain of parent links from the latest checkpoint, whoever sent that landing
and whenever, before the run included; a later landing keeps it on that chain, while a record that
a rollback left off it does not count. It waits while the decided tip is below HEIGHT and ignores
`--min-blocks` and `--max-batch-wait`. It exits nonzero when the checkpoint is at or above HEIGHT
with no landing ending there on that chain, when HEIGHT − p exceeds the batch cap, when the blocks
do not fit one batch, or on a signal. It has no environment variable.

On every network the lander reads `eth_getProof` of the `EtnaStaking` proxy from `--l2.http`,
pinned to the exact L2 block hash, at p and at every height in (p, h). Those heights lie up to
`unsettled_limit` + `maxBatchBlocks` blocks below the L2 head, so give that endpoint a proof
window (reth's `--rpc.eth-proof-window`, 0 by default) of at least `unsettled_limit` +
`maxBatchBlocks` blocks plus a margin, or point it at an archive endpoint. A failed read is
retried, so with a short window the lander waits and retries without landing; a proof that does
not verify stops it. On a switching network, the first landing from S also carries `eth_getProof`
reads of the L2 SignalService and `EtnaStaking` proxies' implementation slots at S from the same
endpoint.

`--chain-config` uses the same authenticated parameters as ABCI. L1 identity is read as full
uint256 from the actual endpoint; an explicit `l1_chain_id` must match. L2 IDs above uint64 are
rejected, never truncated. `--rpc.timeout` and `--proof.timeout` accept
1–3600 seconds and default to 30 and 300 seconds. `--poll.interval` is in milliseconds
(default 1000); it also paces receipt and Raiko2 task polling.

Temporary endpoint failures retry with bounded backoff. Malformed replies stop the lander.
Logs identify failed endpoints without exposing credentials or upstream response bodies.

The public blob payload carries execution blocks only (spec section 5.2, Blob payload). The
`land` input and statement are spec section 6.1 (land). At startup and for each batch the lander
reads the Inbox's L2 chain id, configuration hash and `maxBatchBlocks`. A configuration hash that
matches its own also shows the Inbox is initialized. After proving and before sending it rechecks
the checkpoint frontier and the reference block.

Landings go through the base transaction manager (`base-tx-manager`): it estimates gas, prices a
blob transaction with its blob fee policy, attaches an EIP-7594 sidecar, resubmits with bumped fees
every `--tx.resubmission-timeout` seconds (default 48) and returns the receipt in its first block.
Only fees and the nonce change between resubmissions; the calldata and blobs are the batch's. Each
landing gets a fresh manager, which starts from the account's latest nonce, so a nonce gap left by a
reorg or a send that never reached a mempool cannot outlive one landing. A landing not mined within
`--tx.send-timeout` seconds (default 600) is given up: the lander rechecks the batch and sends it
again.

The lander keeps the batch, its proof and its receipt in memory: a temporary failure reproves
nothing while the batch still lands, and a landing settles once its block is `--confirmations` deep
(default 1, counting its own), or is sent again if a reorg drops that block. A landing that a later
one passes before then is not waited for: the next batch starts from the new checkpoint. A batch
whose own end became the checkpoint has landed, as when a send that timed out is mined later: it
settles at the same depth, counted from the first snapshot block of the current branch that shows
it. The lander keeps no durable state: after a restart it rebuilds the next batch from L1. A landing
still pending from before either lands first, which leaves a batch from the same parent valid (an
overlapping landing), or is replaced at its nonce by the new one.

A gas estimate that reverts stops the lander while the batch is still current; one whose
checkpoint moved meanwhile is rebuilt. Estimation runs on the pending block, so an
`AlreadySettled()` revert is temporary: the batch is kept until the pending landing that covers it
is mined or dropped. A landing mined as a revert after its estimate passed (a
competing landing, or a reference that crossed the 256-block `BLOCKHASH` window into EIP-2935)
is rebuilt with a fresh reference.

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

The lander checks that the completed task proves the batch's digest and that its 89-byte SGX
proof (instance id, instance address, signature) is signed by that instance over
`keccak256("VERIFY_PROOF", l2ChainId, sgxVerifier, digest, instance)`, where `sgxVerifier` is
`--raiko2.sgx-verifier`, the SGX child verifier rather than the Inbox's outer verifier. It lands
the proof as a one-element `ComposeVerifier.SubProof[]` with `SGX_RETH` (4); whether the instance
is registered is checked by L1, at gas estimation. An admission refusal or a proof that fails
these checks stops the lander.

The lander recognizes a backend capacity limit when a task poll returns HTTP 200,
`data.status = "failed"`, `data.etna.error_code = "resource_limit"`, and the expected task ID
and statement hash. If a poll times out or its response is lost, reposting the identical job
preserves that result on Raiko2 so the lander can still read it. The lander rebuilds from the
checkpoint with at most half as many blocks and requests a new proof over the new blobs and digest.
The batch already qualified for submission, so a smaller retry can fall below `--min-blocks`.
A new checkpoint or recovery generation restores the configured limits. If a single block
exceeds capacity, or `--land-to` requires the exact end, the lander stops with a capacity error
unless the checkpoint has moved. Other failed tasks, including failures from older Raiko2
versions without this field, retain the ordinary retry behavior.

A cancelled request is never resubmitted, since Raiko2 answers it with the cancelled task.
From that checkpoint the lander rebuilds at most once per 32 L1 blocks and proves only a batch
whose statement none of its cancelled requests had, as after the finalized reference moves.

The lander's SGX profile requires S = 0 for a first batch. A nonzero S needs a switching
profile. The prover must support the 15-word landing statement and current envelope format.

An authenticated unsupported ruleset pauses preparation until the software is upgraded. The
log reports `software upgrade required`, and
`lander_retries_total{reason="unsupported_ruleset"}` records this separately from RPC or
finality waits.
Use one active lander per signing account. Keep unpruned
Comet blocks, commits and validator sets: the lander reads the archived `/validators` of p and
p + 1, and the blocks from the one carrying p's anchor witness up to p, at most as many blocks
below p as `maxAnchorAge` has seconds (the app never asks CometBFT to prune). Keep EL ancestry/execution state, the `EtnaStaking` proofs above, and
L1 headers, proofs and the fallback key lists the anchors prove (`getFallbackKeys()` at the
anchor's hash or the list's `FallbackKeysUpdated` log; see L1 node requirements). Governance recovery and old-generation nonce reconciliation are covered in the
[recovery runbook](docs/governance-recovery.md#5-start-the-new-services).

### Start decision

Before it opens the ABCI socket, `abci` decides where the node starts, from its app store, its EL
head and own finalized L1 (`crates/abci/src/app/start.rs`), and publishes that start for the Comet
launcher. It first removes an earlier process's publication, so a launcher always waits for this
process's decision. While own finalized L1 lacks what the decision reads (the generation's start,
its landing records, a landing at least 17 above the EL head), it logs `retrying the start
decision` and waits. A store or EL that cannot start the current generation is an operator error:
the process prints `refusing to start: <what to do>` and exits 1, before any ABCI call, without a
safety halt or `fatal-evidence.txt`. Nothing is deleted or moved.

| Case       | App store               | EL head                                                                   | Published start                                   |
| ---------- | ----------------------- | ------------------------------------------------------------------------- | ------------------------------------------------- |
| Resume     | the current generation  | any                                                                       | the stored original genesis document              |
| State sync | empty                   | a checkpoint s above the generation's start, landed on own finalized L1   | the generation's genesis document, the trust root |
| Genesis    | empty                   | the generation's start: S for generation zero, the recovery start c later | the generation's genesis document                 |
| Refused    | a superseded generation | any                                                                       | none: exit 1                                      |
| Refused    | empty                   | any other block, or none                                                  | none: exit 1                                      |

- **State sync.** The EL head s must be on the settled chain of the current generation that own
  finalized L1 retains: following the parent links of the landing records from the latest
  landing reaches s, and s's EL hash is its record's. The EL also needs the state at s, s's
  Etna `extraData` and anchor must agree with own L1, and its blocks must link by parent hash from
  the header floor up to s: max(start, s − U + 1), lowered to s − 255 and to the checkpoint q that
  s's anchor proves when those are lower. The trust root is the newest landing L ≥ s + 17 and its
  slot-257 Comet block hash; the decision waits until such a landing exists, and computes it again
  at every start. A store that holds only the snapshot at s, with the EL still at s, is a state
  sync interrupted before CometBFT stored its state: it is checked and gets a trust root as an
  empty store would.
- **Recovery generations.** The generation's genesis document embeds the EL blocks c − 1 and c.
  A fresh start takes the document from `original-genesis.json` in the data directory when that
  file exists, after checking it against own finalized L1 as state sync checks a chunk's: a state
  sync that CometBFT did not finish leaves it there, and an operator may copy it from any node
  of the generation (its published `comet/genesis.json`). Otherwise the start builds the document
  from own L1 and the EL's blocks c − 1 and c, and refuses an EL that lacks them. An EL installed
  more than 255 blocks above c and past U holds neither, so its state-sync start needs the copy.
- **Superseded blocks above the start.** The EL may keep blocks that the start replaced: an older
  generation's above c, or Unzen preconf blocks above S that no proposal included. A head whose
  `extraData` names an older generation or is not Etna's starts from genesis, and the first commit
  makes the start's chain canonical. Any other EL above the start must be at a landed checkpoint.
- **Refused.** A store of a superseded generation names the recovery steps: move the app data
  directory and CometBFT's data directory aside, and start again. An EL below the start, at
  another block than the start, off the settled chain, without the blocks above the floor or
  without its head's state is refused with the block it lacks.

The publication is the directory `<data-dir>/comet/`, replaced by rename and never changed in
place: `genesis.json`, the stock genesis document exactly as `InitChain` and state sync verify it,
and, for a state-sync start only, `state-sync.json`,
`{"trust_height": L, "trust_hash": "<64 upper-case hex characters>"}`.

The full-node launcher and the validator supervisor read it from `ETNA_APP_STORE` through
`script/etna_comet_guard.py` before every Comet start, and wait until it exists. They install
`genesis.json` as Comet's `genesis_file` when absent, keep an identical one, replace a different
one only while Comet's `db_dir` holds no `blockstore.db` or `state.db` (as after `cometbft init`),
and refuse to start otherwise. A published trust root reaches Comet as `CMT_STATESYNC_ENABLE=true`,
`CMT_STATESYNC_TRUST_HEIGHT` and `CMT_STATESYNC_TRUST_HASH`, in place of any spelling of those
settings in the launcher's environment; without one, Comet gets `CMT_STATESYNC_ENABLE=false`, so
no operator-configured trust root is used. Stock Comet skips state sync once its own state is past
height 0. `[statesync]` `rpc_servers` (at least two of this chain's) and `trust_period` (longer
than the age of L's block; the default 168h covers a fresh trust root) stay in `config.toml`.
Stock CometBFT applies a `CMT_*` override only to a key `config.toml` already has, so a launcher
refuses a published trust root unless `config.toml` has `[statesync]` `enable`, `trust_height`
and `trust_hash`, with any values, as `cometbft init` writes them. It never edits `config.toml`.

#### Join at a landed checkpoint

The pinned version of CometBFT (v0.40.1) cannot start state sync with the `nop` mempool
Etna requires ([CometBFT #6238](https://github.com/cometbft/cometbft/pull/6238)).

1. Install the EL at a landed checkpoint s from a published EL snapshot with
   `etna-el-import install` (`tools/etna-el-import`): `--source` the stopped datadir, `--manifest`
   the published header manifest, `--trusted-el-hash` and `--trusted-state-root` the published
   values of s, and `--trusted-genesis-hash` what `etna-el-import chain-identity` derives from the
   operator's own `--chain`. These flags check the copy's integrity only; the start decision
   authenticates s. The manifest's headers must start at or below the header floor above; it
   holds at most 262,145 headers. The publisher takes s from `served_snapshots` in a serving
   app node's `/status` (ABCI query), so that CometBFT finds peers that serve a snapshot at s.
2. Start `abci` with an empty `--data-dir` and the EL at s. In a recovery generation whose EL
   lacks c − 1 or c, first copy the generation's `genesis.json` into that directory as
   `original-genesis.json`. It publishes the trust root once a landing at least 17 above s is
   final on own L1.
3. Start CometBFT through its launcher on an empty data directory.

The app accepts a snapshot (format 1, one chunk) only at its EL's head s with the state at s, so
CometBFT tries another. It checks the chunk against header(s + 1)'s app_hash and the genesis
document in it against the generation record, and derives the anchor, the generation and the set
for s + 2 from its own finalized L1 and EL. A chunk with the wrong hash is fetched again from
another peer, an invalid candidate is rejected, missing L1 or EL material makes it wait, and an
authenticated contradiction halts it with `fatal-evidence.txt`. A rerun after an interruption
accepts the same s again. The join grants no signing readiness: a validator resumes with its
registered or fallback key and the same chain_id's HRS after matching its own finalized target.

Stock CometBFT does not state sync a node whose own key is the only validator in the genesis
document. When the generation's fallback key list has one key, its holder therefore rejoins in two
steps: start CometBFT on the empty home through `script/start_etna_full_node.py`, with
`priv_validator_laddr` empty, until it follows the chain; then stop it, set `priv_validator_laddr`
and start the validator supervisor on the same home.

Every app node serves snapshots, without `[statesync]` settings, of the landed checkpoints its
anchors prove that a joining node can use: those with another landing at least 17 blocks above
them, newest first and at most 10, because stock CometBFT offers peers only the 10 newest
snapshots an app lists. It keeps those 10 and every newer landing, which becomes usable once a
landing stands 17 above it. It rebuilds each chunk on request from the validator-state segment
logs and the `original-genesis.json` it writes at `InitChain` and at state sync. `/status` lists
the served heights as `served_snapshots`: publish EL snapshots only at one of them, and replace a
published one before its height leaves that list, which happens after 10 newer heights become
usable. A landing the anchors never proved has no app snapshot.

### `abci-genesis`

Reads the Ethereum-final genesis record from L1 and writes the CometBFT `genesis.json`
(48-byte `etna-` deployment-domain chain id, initial height 1, native validator set and the genesis
witness in `app_state`). It never invents values; `InitChain` re-verifies everything. The genesis
validators are the keys of the fallback key list whose hash generation 0's record holds,
each at voting power 1, in ascending order: `abci-genesis` obtains that list at the initialization
block by its hash (`getFallbackKeys()` there, or else the list's `FallbackKeysUpdated` log at or
below it), and `InitChain` accepts the validators only when their list hashes to the generation
record's `fallbackKeysHash`. Genesis verification also checks the configuration hash in Inbox slot
252 against the built-in L2 chain id, `EtnaStaking` proxy and U. Each generation uses the
`maxAnchorAge` in its generation record's fifth word. The start write or recovery copies that value
from the Inbox implementation's immutable. It must be at least 1152 seconds. An Inbox upgrade that
changes it takes effect at the next recovery.

| Flag             | Description                                                                        |
| ---------------- | ---------------------------------------------------------------------------------- |
| `--l1.http`      | L1 node serving the initialization block's state, or the generation key list's log |
| `--l2.chain-id`  | L2 chain id selecting the built-in chain parameters (no L2 node is contacted)      |
| `--chain-config` | Optional TOML overriding the built-in chain parameters (devnet only)               |
| `--out`          | Path of the `genesis.json` to write (default: standard output)                     |

### Launch acceptance

The launch gate, the `minTotalStake` floor and the staking monitoring duties are in the
[acceptance checklist](../protocol/docs/etna/ACCEPTANCE.md); monitor the signing set and the
candidate's total stake with `/signers` and the signing gauges above.

## Run a validator

The walkthrough assumes the Etna Inbox on L1 is initialized with a fallback key list that holds
the validator's native secp256k1eth consensus key, and that its configuration hash matches the
node's built-in parameters; `abci-genesis` and `InitChain` take the genesis validators from the
list whose hash generation 0's record holds and refuse a genesis whose configuration hash
differs.

Stock CometBFT signs with one key, so a fallback key holder runs, for each fallback key, a
validator instance of its own: Comet, the app, alethia-reth and that key's `etna-signer`, each set
up as below. Keep every instance online and following the chain at all times, also while the
candidate set signs: one exit can drop the candidate's total stake below `minTotalStake` and hand
the chain to the fallback key set within a few blocks, and a key can sign then only if its own
instance has caught up. If a third or more of the fallback keys cannot sign, consensus halts until
enough of them return or governance recovery replaces them.

1. **Build the genesis** from L1 (every node must use the same file):

   ```sh
   taiko-client abci-genesis --l1.http http://l1-node:8545 --l2.chain-id 167001 \
     --out ./genesis.json
   ```

   Build `genesis.json` with the release that runs the chain: `InitChain` refuses an
   `app_state` it cannot decode.

2. **Initialize the CometBFT home**:

   ```sh
   cometbft init --home ./cmt
   ```

   The app publishes the same genesis document at its start, and the supervisor installs it in
   place of the one `cometbft init` writes ([Start decision](#start-decision)).

   For a brand-new identity, use the bootstrap-only `etna-signer keygen` and
   `etna-signer pop` commands before registering the key with the L2 `EtnaStaking` contract
   (`pop` signs its registration proof for the staking proxy and L2 chain id) or handing it to the
   DAO for a fallback key list; see the
   [native signer instructions](tools/etna-signer/README.md). They emit public JSON
   for deployment tooling. Never use keygen to recover an existing validator.

   Keep the registered validator's existing `priv_validator_key.json`, its HRS state directory
   (one stock `<chain_id>.json` per chain) and its domains log in private directories outside
   the Comet home, every separate Comet container mount and the app store, with the log on
   another volume than the states (see the
   [signer bootstrap](tools/etna-signer/README.md#bootstrap-a-new-validator)). The key's
   directory must be writable by the signer, which creates its owner lock `<key>.lock` there.
   Preserve every state across every restart; never initialize, reset or replace one to recover
   consensus. The local key created by `cometbft init`
   is an unused random identity: do not replace it with the registered key. Stock
   `DefaultNewNode` also creates this dummy when absent, then replaces it with SocketPV
   for the mandatory listener; remote setup errors abort, with no local fallback. The
   dummy is unregistered and stays at HRS0. Its presence is not authoritative signing state. Only `etna-signer`
   may access the registered private key and signing state. Use separate users or container
   mounts so the Comet process cannot read that private signer directory. The combined image
   enforces a dedicated Comet UID as described below.

3. **Configure CometBFT** in `./cmt/config/config.toml`:

   ```toml
   proxy_app = "tcp://127.0.0.1:26658"   # taiko-client abci's --abci.addr
   priv_validator_laddr = "unix://run/signer.sock"   # validator marker; the supervisor assigns run/signer-<nonce>.sock
   # Or network signing over stock Noise (START-10-6), with the peer ID `etna-signer
   # transport-keygen` printed and ETNA_SIGNER_TRANSPORT_KEY naming that key:
   # priv_validator_laddr = "noise://<signer-peer-id>@127.0.0.1:26659"

   [mempool]
   type = "nop"                          # user transactions travel over the EL's devp2p

   [consensus]
   timeout_commit = "4s"                 # block cadence; at least the deployment manifest's floor

   [p2p]
   persistent_peers = "<sentry id>@<host>:26656,…"   # the only nodes this validator dials
   pex = false                           # no peer exchange
   max_num_inbound_peers = 0             # no inbound slot for unlisted nodes
   unconditional_peer_ids = "<sentry id>,…"           # exactly ETNA_P2P_INBOUND_PEER_IDS
   ```

   Leave `create_empty_blocks = true` (the default). A `tcp://` `priv_validator_laddr` is refused:
   its stock listener generates a fresh identity at every start, so neither side could
   authenticate the other. In Noise mode the supervisor derives the peer ID the signer pins from
   Comet's persistent node key (`config/node_key.json`, created by `cometbft init`) and refuses
   to start without it.

   A validator exchanges P2P messages only with nodes its operator lists, such as its own sentry
   nodes (START-10-6): it has peer exchange off, dials only `persistent_peers` and accepts an
   inbound connection only from the listed IDs. Stock CometBFT v0.40.1 writes a peer's consensus
   message to the WAL before it verifies it and allows 40 inbound peers by default, so unlisted
   direct peers could push the WAL past its 1 GiB limit within seconds and cost the validator
   same-height resumption (LIMIT-12-2). The supervisor refuses to start a validator unless
   `p2p.pex = false`, `p2p.max_num_inbound_peers = 0`, `p2p.unconditional_peer_ids` holds
   exactly the comma-separated IDs in `ETNA_P2P_INBOUND_PEER_IDS` (none when unset), and nothing
   else dials: `p2p.seeds` empty, `p2p.seed_mode = false`, `rpc.unsafe = false` (its
   `dial_peers` would dial any node) and `p2p.libp2p.enabled = false`.

   Every validator also keeps three CometBFT v0.40.1 settings at their stock defaults (SPEC
   START-10-6). Leave them out or set them to exactly these values; the supervisor refuses to
   start when one differs:

   ```toml
   [blocksync]
   adaptive_sync = false

   [consensus]
   double_sign_check_height = 0
   block_time_tolerance = "1m0s"         # 60 s; "60s" and "1m" are accepted too
   ```

   The supervisor reads `block_time_tolerance` as Comet does, so it accepts any spelling of
   exactly 60 s (a Go duration string such as `"60000ms"`, or the integer `60000000000` in
   nanoseconds).

   Keep the node's clock synchronized with NTP well
   inside the 60 s tolerance (SPEC CONS-3.4-12): stock CometBFT judges a block invalid when its
   time is not earlier than the node's clock plus the tolerance, so a node whose clock lags that
   far prevotes nil, and once more than 2/3 of the voting power prevotes for or decides the block
   anyway, its consensus stops, and its block sync stalls, until it is restarted after its clock is
   corrected.

   Every validator also sets `[consensus] timeout_commit`, the block cadence, no lower than the
   floor the deployment manifest pins, `configuration["consensus.timeout_commit"].min` in
   `comet-manifest.json` (`4s`, for the ~4 s block-time target); the supervisor refuses to start
   a validator below it. On a validator the same setting is how long Comet waits for late
   precommits after a block before the next height starts: a precommit it processes after that
   counts as a miss, and a candidate member that misses `missLimit` consecutive blocks this way is
   penalized like an offline one, again at every further `missLimit` blocks, and releases its
   seat at `missReleaseLimit` or earlier if a penalty leaves it below `minStake`.
   Comet reads the value as a Go duration string (`"4s"`,
   `"4000ms"`) or a bare integer in nanoseconds, and uses its stock `1s` when it is unset, which
   the shipped floor refuses. Full nodes do not check the floor.

   These checks read the effective values: every spelling in `config.toml` (Viper folds key case
   and reads literal dotted keys), or the stock default when there is none, and every `CMT_*`
   override in the supervisor's environment, which Comet inherits, in both the `CMT_P2P_PEX` and
   the copied `CMTP2P_PEX` spelling (`CMT_CONSENSUS_TIMEOUT_COMMIT` and
   `CMTCONSENSUS_TIMEOUT_COMMIT` for the floor). Each candidate must pass, an override that cannot
   be evaluated exactly is refused, and so are a `CMTHOME`/`TMHOME` that would move Comet off
   `ETNA_COMET_HOME` and an explicit Comet argv (`ETNA_COMET_COMMAND_JSON`) that sets any of these
   settings, `db_dir`, `db_backend`, `node_key_file` or `priv_validator_laddr` by flag. Keep the
   values in `config.toml`. The supervisor reads `config.toml` and the app's published start again and repeats
   every check before each Comet start, not only when it starts, since Comet reads its files
   afresh each time; a start that fails a check stops the supervisor (exit 1, naming the setting)
   before any child of that start runs, so signing stays closed until the operator fixes it.

4. **Start alethia-reth** with Etna active and the agreed L2 genesis allocation (devnet example):

   ```sh
   alethia-reth node --chain ./etna-l2-genesis.json --devnet-etna-timestamp 0 \
     --http --http.api eth,net --authrpc.addr 127.0.0.1 --authrpc.jwtsecret ./jwt.hex
   ```

`etna-l2-genesis.json` must preserve the pinned Alethia devnet genesis fields outside
`alloc` and include the canonical EIP-4788 beacon-roots and EIP-2935 history-storage
predeploy code at their protocol addresses. The timestamp override alone does not install
these contracts. Build the allocation with the
Etna genesis builder, `packages/protocol/script/layer2/build_etna_genesis.py`, and use the same
resulting block-0 hash/state root when initializing the Inbox; `InitChain` checks the hash, which
commits the state root, against the local EL. Validate both predeploy runtimes in the allocation before
committing those values to the Inbox.

5. **Start the app**, then the **guarded signer and CometBFT**. The app must listen first:

   ```sh
   taiko-client abci --l1.http http://l1-node:8545 \
     --l2.http http://localhost:8545 --l2.auth http://localhost:8551 --jwt.secret ./jwt.hex \
     --data-dir ./abci-data --fee-recipient "$L2_FEE_RECIPIENT"
   ```

   ```sh
   # Build the host helper with Go 1.27.2 (also packaged as /app/etna-signer in the image).
   just signer
   # Once per chain_id, with the signer stopped: create its HRS and log it. The domains log
   # was created once with `init-domains-log`, on another volume than the HRS directory.
   ./target/etna-signer/etna-signer init-state --chain-id "$(jq -r .chain_id genesis.json)" \
     --priv-key /private/key/priv_validator_key.json \
     --priv-state "/private/hrs/$(jq -r .chain_id genesis.json).json" \
     --domains-log /private/domains/domains.log
   # In another terminal, supervise the signer and stock Comet together.
   ETNA_COMET_HOME="$PWD/cmt" ETNA_APP_STORE="$PWD/abci-data" \
     ETNA_SIGNER_BIN="$PWD/target/etna-signer/etna-signer" \
     ETNA_PRIV_KEY=/private/key/priv_validator_key.json \
     ETNA_PRIV_STATE_DIR=/private/hrs \
     ETNA_DOMAINS_LOG=/private/domains/domains.log \
     ETNA_CHAIN_ID="$(jq -r .chain_id genesis.json)" \
     bash script/start_etna_validator.sh
   ```

   The signer serves only `<ETNA_PRIV_STATE_DIR>/<ETNA_CHAIN_ID>.json`, one schema-3 signer state
   per full chain_id, and exits 3 when the signing state is lost or uncertain, as the signer's
   [refusal matrix](tools/etna-signer/README.md#refusal-matrix-and-exit-codes) lists.

   The supervisor serves the signer's private channel at `<run>/signer.sock` in its run directory,
   `ETNA_SUPERVISOR_RUN_DIR` (default `<app-store>/supervisor`, created mode 0700 and refused if
   another UID owns it, it is open to others or it is a symlink). Through it the signer binds its
   key to the Comet home's store instance ID, `<comet-home>/data/etna-store-instance`, and fences
   its last signed height whenever continuity is not established
   ([Store binding and the height floor](tools/etna-signer/README.md#store-binding-and-the-height-floor)).
   Never copy that file between homes or restore it with an older database.

   A restarted pair can resume at an undecided height only through a confirmed
   [same-height replay](tools/etna-signer/README.md#same-height-replay), which needs the
   supervisor's log observer: set `log_format = "json"` in config.toml, keep the consensus module
   at Info (`log_level = "info"`, the stock default, or for example `consensus:info,*:error`) and
   use goleveldb stores. The supervisor checks these settings, with their `CMT_*` and argv
   overrides, before every Comet start. A start with another configuration reports
   `etna_supervisor_log_observer_disabled`, naming the failed setting: that restart fences the last
   signed height, and `stop-on-precommit` refuses to arm. A restart of every validator at the same
   undecided height then stalls that height until governance recovery.

   The host supervisor requires Bash and Python 3.11+ (`tomllib`); the production image
   includes Python, the signer, this supervisor and stock Comet v0.40.1 (source
   `22a34944f1b94d090d8a485433716cea8029a596`). Validators run the official upstream executable
   (CONS-3.1-1). [`comet-manifest.json`](comet-manifest.json), installed as
   `/app/comet-manifest.json`, is the deployment manifest: for each supported platform it names
   the upstream release artifact, the executable's digest, the source commit, the published build
   recipe and flags, and the configuration the supervisor enforces, including the validators'
   `timeout_commit` floor; a manifest of another schema than 2 is refused. On linux/amd64 the
   image copies `/usr/bin/cometbft` from the official image
   `cometbft/cometbft:v0.40.1@sha256:3a12f442…` (platform manifest `sha256:58bdcbd3…`) and checks
   its sha256 `a80afbf6…`; the supervisor checks the digest again before every Comet start, since
   a reported version string alone does not identify the build (the official executable also
   reports `0.39.0+22a3494`). It copies the executable into a sealed memfd, hashing the bytes as
   it copies them, and execs that copy (`/proc/self/fd/<n>`), so the bytes it hashed are the bytes
   that run: a later write to the file or a rename over its path cannot reach them. This needs
   Linux with an executable memfd (`vm.memfd_noexec` below 2); the copy stays in memory while that
   Comet runs. Upstream published no arm64 executable for v0.40.1: the GitHub
   release has no assets, and the official linux/arm64 image holds the same x86-64 executable.
   The arm64 image therefore keeps an unmodified source build only for development, and the
   supervisor refuses to start a validator on linux/arm64, naming that reason. `ETNA_COMET_MANIFEST`
   names another manifest, for example the one `script/build_stock_comet.sh` writes for a local
   source build in tests. CI checks every bundled ELF against the declared matrix platform before
   publishing the multiarch tag; emulated execution alone is insufficient.
   Its default entrypoint remains the app; the validator supervisor container uses
   `command: ["python3", "/app/script/etna_validator.py"]` with the same environment below.
   Run the app in a separate container sharing the private app-store socket and persisted
   state mounts; do not expose the socket outside the pod. The image runs supervisor/signer
   as root and drops the stock Comet child to UID/GID 10001 (`ETNA_COMET_UID/GID`). Prepare
   its persistent home owned by 10001, with `<comet-home>/run` owned by 10001, mode 0700 and
   not sticky (the supervisor refuses a sticky `run/` or one not owned by the Comet UID;
   without CAP_FOWNER it could not remove Comet's stale socket from a sticky `run/`); keep
   registered key, HRS directory and domains log root-owned 0600 in private directories outside
   that home and the app store. The Unix signer listener lives in that `run/`, never in the app's 0700 private
   store. This prevents the Comet child from reading registered signing secrets. The
   supervisor needs root with exactly CAP_SETUID and CAP_SETGID (start Comet as
   `ETNA_COMET_UID/GID` without supplementary groups), CAP_KILL (stop that Comet) and
   CAP_DAC_OVERRIDE (traverse the Comet-owned home and `run/`, connect the root signer to
   Comet's socket, and remove stale `run/signer-*.sock`); it needs no CAP_FOWNER or
   CAP_CHOWN. Comet runs as UID 10001 with zero effective capabilities. Persistent Comet
   volume ownership is prepared separately. The HRS state and its directory must be writable
   for atomic replacement. The key file may be read-only, but its directory must be writable for
   the signer's `<key>.lock`, so a read-only mount such as a Kubernetes Secret volume cannot
   hold the key directly: the signer exits 1. The domains log's directory must be writable too:
   the supervisor writes the `<chain_id>.signer-unsafe` marker beside the log, and the signer
   holds a lock on the log while it serves. The supervisor requires
   `priv_validator_laddr`, signing paths outside the Comet home and app store, and a matching
   genesis chain ID. A `unix://` value only selects Unix mode and is preferred; `noise://`
   uses stock Noise with both transport peer IDs pinned, and bare `tcp://` is refused. A
   nonvalidator full node, a sentry included, runs stock Comet without the signer, using an
   unregistered local identity, through `python3 /app/script/start_etna_full_node.py` with
   `ETNA_COMET_HOME` and `ETNA_APP_STORE` set. That launcher refuses a `priv_validator_laddr`,
   holds a writer lease beside the home and makes the supervisor's pre-start checks
   (`script/etna_comet_guard.py`) before it execs Comet, after it reads and checks `config.toml`
   under that lease: it waits for the app's published start and installs its genesis document
   ([Start decision](#start-decision)), the executable's sha256 must be the one the deployment
   manifest pins (CONS-3.1-1), and the pending-evidence store below is deleted (CONS-3.1-10). It
   execs the sealed copy it hashed, with the published trust root, as the supervisor does.

   Every time it starts Comet, with Comet stopped, the supervisor (and the full-node launcher,
   under its writer lease) deletes the node's pending-evidence store, `<db_dir>/evidence.db` (stock goleveldb or pebbledb; `data/evidence.db`
   by default), and nothing else: the WAL, block and state stores, the app and EL stores and the
   signer's files stay (CONS-3.1-10). No block commits evidence (`evidence.max_bytes = 0`), so only
   expiry bounds the stock pool, and restarting a node under pressure empties it (LIMIT-12-22).

   Every Comet signer transport opens a new local trust session through the app's private
   mode-0600 `<data-dir>/checkpoint-trust.sock`; each signature needs a fresh reply for that
   session that names the served chain ID, phase `ready` and the request's height as
   `eligible_height` (SYNC-9-10). The session, denial, restart and latch rules are in the signer
   README ([Supervision and trust](tools/etna-signer/README.md#supervision-and-trust) and
   [the restart table](tools/etna-signer/README.md#supervisor-restarts-and-latches)).
   Halted trust, another chain_id, an unsafe signer exit or unexplained Comet exit creates
   `<data-dir>/validator-supervisor.halted` and leaves the supervisor alive and quiescent.
   Never delete or replace an app store holding that latch or a
   `<data-dir>/validator-supervisor.signer-unsafe` record; before running a validator on a new app
   store, check for both. Container restart cannot clear a retained signer fence, signer-unsafe
   record or marker, or halt latch. Repair the underlying cause and review durable evidence before
   explicitly removing it. A Comet home whose `run/signer-<16 hex>.sock` path would exceed 103
   bytes (the macOS `sun_path` limit) fails startup.

   On restart, CometBFT replays missing app commits while signing stays closed until the app
   authenticates its own latest finalized-L1 checkpoint and links it to durable committed
   state. A Comet-only restart/reconnect rearms trust. Keep WAL,
   blockstore, app state and FilePV state intact. Shutdown stops and reaps Comet before the
   signer; keep the app available until Comet has stopped. A signature already authorized by
   a fresh check can finish after a concurrent app crash; there is no cross-process atomic
   revocation guarantee.

   Read app `/trust` or `/status` through `abci_query` for Etna readiness. Stock Comet
   `catching_up=false`, Pod Ready and a moving EL head do not establish checkpoint trust.
   Keep a responsive observer peer with intact Comet history available for catch-up. On the
   pinned binary, a peer blocked waiting for an unavailable signer can also block consensus
   history gossip. An explicit signing-key handoff can restart that retained-history peer as
   an unregistered observer while preserving its Comet home/WAL and the real signing files.

   Public Comet/EL RPCs need a separate readiness-enforcing gateway if trusted output must be
   withheld before Ready; the signer controls signatures, not those public endpoints.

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
- **Fallback key lists.** Every node (its start decision included), the lander and `abci-genesis`
  obtain each fallback key list that an anchor or a generation record proves by
  its hash (spec SYNC-9-16): first `getFallbackKeys()` by `eth_call` at the anchor's L1 block
  hash, which needs that block's state, and failing that the Inbox's `FallbackKeysUpdated` log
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
  validator also for the anchor witnesses it proposes, and so does `abci-genesis`. Enable the
  `debug` namespace on the L1 node (e.g. `--http.api eth,debug`). The specification asks it only
  of validators, but without it the app re-encodes the header from `eth_getBlockByNumber`, which
  works only while it knows every header field (it knows those through Amsterdam). After a later
  L1 fork adds one, the trust check waits and proposals fail, with an error naming the unknown
  fields, until the namespace is enabled.
- `abci-genesis` reads the initialization block and the generation key list there; a node
  without that block's state gives the list from its `FallbackKeysUpdated` log instead.

### L1 beacon node requirements

The Unzen driver, behind `driver`, `whitelist-preconfirmation-driver` and `etna-handoff`, reads
each proposal's blobs from the L1 beacon node set by `--l1.beacon`, through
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
- Bound CometBFT's termination with the process supervisor: a disconnected app does not
  guarantee CometBFT exits. After an app crash, explicitly stop/reap CometBFT before restarting
  the pair; allow the supervisor to send SIGKILL when its graceful stop expires. Preserve the
  CometBFT home, validator signing state and ABCI store so the normal handshake can recover.
  This is a CometBFT process-lifecycle limitation, not a request to edit or discard chain state.
- The normal handshake cannot resume one case: a crash inside the first block of a generation
  whose `initial_height` is above 1. Repair it offline with `etna-comet-import repair-first-block`,
  as [First-block repair](docs/first-block-repair.md) describes.
- A crash after stock state sync saved its state at s but before it saved block s + 1 leaves an
  empty block store, on which stock CometBFT panics at its next start (`state (s) and store (0)
height mismatch`). Before every CometBFT start on goleveldb stores, the launchers run
  `etna-comet-import mark-state-sync-height`, which sets stock's offline state-sync height to s in
  exactly that shape, so that stock resumes block sync from s + 1. It changes nothing otherwise,
  and a failure is logged without blocking the start. A crash before stock also saved the commit
  for s leaves nothing to resume from: the launchers refuse to start CometBFT on those stores and
  say to keep the signer state, move `state.db` and `blockstore.db` aside (on a validator also
  `data/etna-store-instance`, so that the rebuilt stores get a fresh instance ID), and start
  again, which joins by state sync.
- Before it opens its ABCI socket, the app establishes the boundary it reports (CONS-3.1-9),
  independently of `Info` and every other CometBFT callback and with signing closed: it
  re-executes the committed blocks alethia-reth lacks from the execution bodies it retains,
  starting at the last state alethia-reth holds, and compares alethia-reth's canonical hash at
  the committed head with its own (and, for a state-synced store, the block and state at
  `execution_floor`). When a retained body, or alethia-reth's own state at the generation start
  or that floor, is unavailable, the app points alethia-reth at the head so that it can sync
  the blocks from its peers, names the height that lacks material in its log and as the trust
  reason on the private control socket, and retries without opening the socket. A
  contradiction (alethia-reth serving or accepting another block at a committed height) is a
  safety halt: the app records fatal evidence and exits 2 before CometBFT can connect. So the
  handshake of a CometBFT started with the app never meets a misaligned app. The handshake
  `Info` of each later set of ABCI connections, as after a CometBFT restart under a running
  app, checks again as a defense, from the same retained inputs and never waiting for
  CometBFT; RPC `/abci_info` calls on the open connections answer from the committed state.
  The app answers requests one at a time and finishes each one even after CometBFT has
  disconnected, so a CometBFT-only restart is re-checked only when the app is not stuck in a
  request: the new handshake's `Info` waits until the request in progress has been answered.
  On a validator a CometBFT restart also reconnects `etna-signer`, and every new trust session
  re-checks the committed head before signing reopens.
- If alethia-reth loses its recent execution tail while the app remains running, preparation,
  proposal validation and cold/cached finalization repair the committed parent before retrying
  execution. Startup `Info` uses the same local execution archive before peer sync. A Prepare
  deadline cancels only its waiter: context-bound payload recovery continues across rounds.
  The owned task never sends forkchoice; a live handler checks its result and canonicalizes the
  committed head. Commit, context replacement and app drop abort obsolete work. Retries are
  logged with backoff. `ProcessProposal` points forkchoice only at the trusted committed head;
  it never makes an undecided peer proposal canonical to repair missing history.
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

- Readiness is the trust phase alone:
  `/trust` reports it as `phase` and `/status` as `trust_phase`, one of `acquiring`,
  `catching_up`, `ready` or `halted`, and only `ready` means trusted. The signing gate reads the
  same value, so no signature needs an L1 read of its own. While closed, neither reports a
  `trusted_consensus_head` and `/trust` names no `eligible_height`; `trust_target` shows the
  latest known checkpoint and `trust_reason` why trust is still closed. Info, InitChain and
  historical Finalize/Commit replay continue normally meanwhile.
- A trusted node keeps following its own finalized L1 view (SYNC-9-6a). An
  unavailable read keeps the matched result and pauses further reads for 1 s, doubling up to
  30 s.
- Checkpoint ancestry (CONS-3.4-16): `ProcessProposal` counts a conflict as `checkpoint_conflict` or
  `checkpoint_above_parent` in `abci_process_rejected_total`, logged at ERROR.
- Anchor interval (CONS-3.3-4): a move at a multiple of 64 takes the newest finalized
  block the own L1 first showed at least `--anchor.hold` seconds ago (default 12, one L1 slot)
  and keeps the parent's anchor when there is none, so validators slightly behind do not reject
  the proposal. The hold counts from the first read that showed the block, which the checkpoint
  trust worker makes about once a second on every node, not from the node's own turn to
  propose. `maxAnchorAge` should cover the interval
  (spec PARAM-11-5, LIMIT-12-34), or anchors move when they age out.
  `abci_l1_finality_lag` routinely reaches several hundred L1 blocks.
- Checkpoint fence: `FinalizeBlock` passes the `lastCheckpoint.hash` proven by the block's
  anchor as forkchoice `finalized`. alethia-reth rejects a head that does not descend from it
  with `-38002` (invalid forkchoice state), and the app stops with a safety halt.
- While untrusted, forkchoice passes `safe = 0`, so a replayed candidate never becomes the EL
  safe head, and still passes the historical checkpoint as `finalized`. Syncing alethia-reth to
  a block the app already persisted (at `InitChain`, at the handshake `Info`, or when a trust
  session finds alethia-reth missing the committed head) passes 0 for both `safe` and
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
- Keep the state needed for replay and the lander's historical staking proofs. Leave
  `--engine.allow-unwind-canonical-header` disabled to protect the canonical head.

## Development

```sh
just fmt        # pinned nightly rustfmt + cargo sort (never call cargo fmt directly)
just fmt-check
just clippy     # doc lints on library code, then every target with -D warnings
```

### Tests

The [client conformance vectors](crates/abci/tests/fixtures/etna_conformance/README.md) hold
model regressions (`block_rules`, `block_size`), which establish no conformance
to the latest Etna specification, and two client-owned families transcribed from the
specification, `miss_bitmap` and `candidate`, which run the client's `missBitmap` derivation and
signing-set decision; the fixture README records their provenance. Staking contract vectors
belong to the contract harness.

- `just unit` runs all unit tests, the Docker-free CLI startup/shutdown and entrypoint cleanup
  process tests and abci's Etna conformance vectors, then the workspace doctests. No Docker needed.
  By default, it runs lander's library test binary in one process to load the KZG trusted setup
  once. With extra arguments, nextest also runs lander's library tests and applies the filters.
- `just test` runs the serial Docker integration scenarios in `crates/abci/tests`,
  `crates/lander/tests`, `crates/test-harness/tests` and `bin/client/tests`. ABCI scenarios cover single validator,
  anchor finality, restart and lost-state replay, back-pressure, generation
  bump and an L1 finality stall that pauses and resumes L2. Lander scenarios cover actual Inbox
  blob transactions, multi-block batching, four native validators, beneficiary fees, dummy
  0x00 landing, signer timeout recovery and offline catchup with retained HRS and Comet block
  IDs at or above the committed anchor's checkpoint,
  execution-DA replay, permissionless overlap races,
  verifier rejection, an L1 reference past the BLOCKHASH window, stock CometBFT collection, and
  actual-CLI SIGKILL/SIGTERM restarts, minimum/timeout batching, and pressure flushes; runner unit
  tests cover competing progress and reverts, and the Raiko2 job, polling and SGX signature
  checks run against a stub service.
  The test-harness devnets plant a `minTotalStake` of 2^256 − 1, and the contract-backed fixtures
  initialize the real Inbox with it, so their generation keys sign every height unless a
  scenario lowers it. The staking scenarios do: they register bonds on the L2 `EtnaStaking`
  predeploy from the harness genesis's premint and cover the candidate taking over, the
  missed-signature penalties and the seat release with the owner's top-up that takes the seat
  again, exits, the maximum `minTotalStake`, both DAO recovery sequences, and landing across a
  switch.
  Each scenario boots its own devnet through the docker CLI (anvil as L1, alethia-reth,
  CometBFT), with phases that need the same history sharing one, so they run one at a time.
  CI runs two lanes in parallel. The `native` lane runs `taiko-client::governance_recovery`
  and `abci::staking`. The `devnet` lane runs all other scenarios.
  Set `TAIKO_CLIENT_RS_TEST_LANE` to `native` or `devnet` to run one lane locally.
  Extra arguments go to `cargo nextest run`. Use `just test --test staking` for the staking suite.
  Pull requests skip the L1 finality stall. `just test-full` runs every scenario, as CI does
  on main and on manual dispatch.
  `tests/entrypoint.sh` lists selected cases before Docker checks and prepares their images and
  native helpers. For example, `just test --test cleanup` only needs the Foundry 1.8.5 image.
  The recovery image is built for its Linux consumer. On an ubuntu or
  debian Linux host, that image is the test-only `tests/docker/recovery-runtime.Dockerfile` on
  the host's own distribution, holding the client binary the listing built and the host-built
  signer and Comet helpers; other hosts build the production `Dockerfile`, which compiles the
  release binaries. Without `ALETHIA_RETH_IMAGE`, the entrypoint builds the pinned EL source once
  into the local `alethia-reth:etna-<revision>` image (the production `execution-runtime` target)
  and reuses it while present; it never pulls that image. CI sets `ALETHIA_RETH_IMAGE` to the
  published image of that revision instead.
  Unsupported nextest run-only options conservatively prepare all images and helpers, after listing
  without those options. Override images with `ANVIL_IMAGE`,
  `ALETHIA_RETH_IMAGE`, `COMETBFT_IMAGE` and `LANDER_ANVIL_IMAGE`, or set
  `PULL_POLICY=missing` to reuse local images. `just unit` also verifies the committed contract
  artifact hashes.
  Harness RPC ports bind to host loopback. SIGINT/SIGTERM remove resources owned by the interrupted
  test process; the entrypoint and CI use the shared `taiko-client-rs.test-run` Docker label to
  remove any leftovers from that run, including lander fixtures. Set `TAIKO_CLIENT_RS_TEST_RUN`
  to a unique identifier when supervising a direct cargo/nextest run and retaining an external
  cleanup fallback for SIGKILL.

- `just runtime-image-test IMAGE linux/arm64` (or `linux/amd64`) smoke-tests the actual Linux runtime composition, native
  bootstrap, Comet UID isolation and unchanged HRS without a Rust rebuild. Build the
  `runtime-tools` Docker target with repository-root context first. Multiarch final image CI
  remains required before deployment. The smoke requires an explicit platform and checks
  Comet, signer and, in a release image, client ELF architecture before child startup.
- `just verify` is the complete merge gate: the Go signer tests, the supervisor and test-script
  regressions, formatting, strict clippy, fast tests, the EL import helper's checks, committed
  artifact reproduction and all Docker scenarios (`just test-full`). Smoke is an iteration aid and never replaces this gate.

Regenerate lander ABI/deployment fixtures from `packages/protocol` when their inputs change, with
`script/gen_lander_artifacts.sh`. The script installs pnpm dependencies before Foundry, builds the
Inbox and the root-only `EtnaSignalService` with their test fixtures and the L2 `EtnaStaking`, its
proxy and the L2 TAIKO token, verifies compiler source hashes, formats generated JSON, and records
ABI/bytecode/compiler provenance. Run it twice and require identical generated output. The export
includes the `EtnaSignalService` that L1 runs. Test adapter updates and execution are separate from
this artifact refresh. The client's unit tests also read the Etna vectors shared with the contracts
(`testdata/etna_vectors/vectors.json`), which the protocol package generates.

Regenerate the legacy Inbox and Anchor Rust bindings with `script/gen_bindings.sh`.
It uses the workspace's Alloy dependency.
Generated binding sources must not be edited or formatted manually.
`just check-lander-artifacts` (the CI job "Lander Artifacts") regenerates both the Etna artifacts
and legacy bindings and fails unless every generated file equals the committed one. CI runs it on
client changes, not on contract changes, so the next client run catches stale files.
Regenerate test-only `InboxSetter` and `FeeRoutingFixture` artifacts with
`script/gen_test_harness_artifacts.sh`; given an alethia-reth checkout at the pinned revision
(`script/gen_test_harness_artifacts.sh /path/to/alethia-reth`), it also
regenerates the harness's devnet genesis: alethia-reth's devnet genesis with the Etna
predeploys laid over it, including the root-only `EtnaSignalService` behind the L2 SignalService
proxy, `EtnaStaking` and bridged TAIKO with a devnet premint. It
verifies compiler settings and source hashes and records
bytecode provenance. Run that generator twice with identical output as well.

## License

See the [LICENSE](../../LICENSE) file for details.
