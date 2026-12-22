# Offline stock Comet first-block repair

Build from `tools/etna-signer` using the module's pinned Go toolchain:

```sh
go build -mod=readonly -o etna-comet-import ./cmd/etna-comet-import
go test -race -mod=readonly ./...
```

Package this binary beside `etna-signer` in runtime images. It is the offline
store tool that CONS-3.1-1 permits for the certified first-block repair of
CONS-3.1-9 ([below](#first-block-repair)): it links the pinned CometBFT v0.40.1
module and GoLevelDB only to read and write the native stores, unforked. Run it
with CometBFT stopped and the signer disconnected. It starts no service, never
runs consensus or signs, loads no signing keys and never reads or writes FilePV
state, signer state or the consensus WAL.

## First-block repair

When a generation's `initial_height` is above 1, stock CometBFT v0.40.1 stops at
its handshake after a crash between saving the generation's first block and
saving that block's state: its state stays at height 0 and its handshake
requires the block store to be at most one block above it (CONS-3.1-9). The
operator procedure is in
[First-block repair](../../../../docs/first-block-repair.md).

```sh
etna-comet-import repair-first-block --home /stopped/comet/home \
  --backup /absent/backup --app tcp://127.0.0.1:26658 [--peer-export first-block.json]
etna-comet-import export-first-block --home /stopped/comet/home > first-block.json
```

`repair-first-block` needs CometBFT stopped (it opens `state.db` and
`blockstore.db` read-only first, which fails while CometBFT holds them), the
signer fenced, and the app (`taiko-client abci`) serving `--app`. In order, it:

1. copies `<home>/data` to `--backup` (absent, outside `data/`) and syncs the
   copy; the original block store with its seen commit, the state store, the WAL
   and the evidence store are never deleted;
2. takes the first block and its seen commit from the block store, or, when the
   block store holds no block, from `--peer-export`, and checks them against the
   home's genesis: canonical protobuf, chain_id and `initial_height`, no evidence
   (CONS-3.1-10), and a commit with more than 2/3 of the genesis committee's
   power for the full BlockID (stock `VerifyCommit`). A peer export must certify
   its block. When the stored seen commit does not certify the stored block, a
   peer export of the same BlockID supplies the commit (`"source": "peer_commit"`);
   without one the repair stops. A certified peer block that differs from the
   stored one is a contradiction (exit 2);
3. asks the app for `Info` and, before it writes anything, refuses an app at
   another height (exit 2) and an app at the first height without a kept
   FinalizeBlock response carrying the app's own app hash. Only then, and only
   if it will change the stores, does it write a fresh store instance ID,
   `<home>/data/etna-store-instance` (32 lowercase hex characters and a newline,
   mode 0600, by temporary file, rename and directory sync), so the signer
   fences through the last height its key signed (RECOV-8.2-2). It then writes
   the block store: a peer's block through stock `SaveBlock`, or a peer's commit as the
   seen commit (stock's `SC:h` key, synced), from which stock consensus rebuilds
   its LastCommit. It applies the block with the stock handshake's own steps: at
   app height 0, InitChain from the genesis (the state is saved as stock saves it)
   and stock `BlockExecutor.ApplyBlock` against the app, so the app runs
   FinalizeBlock and Commit and executes the block on its EL; at the first height
   (the app committed before the crash), stock's mock-app replay of the kept
   response. A FinalizeBlock result that differs from a kept response is refused
   before stock saves anything (exit 2);
4. reads back the state (the first height and BlockID), the block store (the
   block and a certifying seen commit) and the app's `Info` (the first height and
   the state's app hash), and prints one JSON line:

```json
{
  "height": 1001,
  "block_id": { "hash": "0x…", "parts": { "total": 1, "hash": "0x…" } },
  "app_hash": "0x…",
  "source": "local",
  "applied": "executed",
  "backup": "/absent/backup",
  "store_instance": "<32 hex>"
}
```

`source` is `local`, `peer` or `peer_commit`. `applied` is `executed`,
`replayed` (the kept response) or `already_repaired` (a rerun after the state
was saved, which only checks, apart from installing a peer's commit over a
damaged seen commit). `store_instance` is the ID this run wrote, and empty when
it changed nothing. Exit 0 means the home is repaired and stock CometBFT's
handshake finds its state, block store and app at the first height. Exit 1 is
any other failure. A refusal leaves the stores and their instance ID as stock
left them, apart from the backup; a failure after the block store was written
leaves the certified block and its certificate there, and stock's own write
order tells a rerun whether to execute or replay. Either way the operator fixes
the cause and reruns with a new `--backup`.

Both commands read only goleveldb stores at the stock default `db_dir`,
`<home>/data`. They read `<home>/config/config.toml` first and refuse, before
reading, copying or writing anything, a `db_backend` other than `goleveldb` or a
`db_dir` that does not resolve to `<home>/data` (in any key spelling; a relative
one is rooted at the home, as stock does). A home without `config.toml` has the
stock defaults. `CMT_*` overrides are not visible to an offline tool: do not set
them for these settings.

`export-first-block` prints the certified first block of a stopped home as one
`blocks.jsonl` line: the original block, its own-height commit (C:h if the node
saved the next block, else the seen commit) and the genesis keys and powers. It
refuses a block the genesis committee did not certify.

## Interrupted state sync

Stock state sync saves the state at the snapshot height H and the seen commit of H, then
block-syncs from H + 1, keeping that height only in memory. After a crash before block H + 1 is
saved, every stock start panics in the block-sync reactor: `state (H) and store (0) height
mismatch, stores were left in an inconsistent state`. Stock's own offline bootstrap (`cometbft
bootstrap-state`) records H for exactly this shape as the state store's offline state-sync height,
which stock reads, and then clears, at every start.

```sh
etna-comet-import mark-state-sync-height --db-dir /stopped/comet/home/data
```

`mark-state-sync-height` sets that height to H only when the goleveldb stores in `--db-dir` hold a
state at H > 0, an empty block store, the seen commit of H and no marker (absent, or the 0 stock
leaves at every start), and prints `{"state_height": H, "marked": true, "missing_commit": false}`.
In every other shape, absent stores included, it changes nothing and prints `"marked": false`.
When state sync stopped after it saved the state at H and before it saved the seen commit of H, the
stores hold a state at H > 0, an empty block store and no seen commit: stock cannot start on them,
and nothing can mark them, so it prints `"missing_commit": true`. It decides on read-only
stores first, so the files of every other shape stay as they were, and it fails, changing nothing,
while CometBFT holds the stores. It writes no store instance ID: the stores keep their content, and
stock writes the same key at every start.

The validator supervisor and the full-node launcher run it as the Comet UID before every CometBFT
start on goleveldb stores whose `db_dir` has `state.db`, from beside `ETNA_SIGNER_BIN`
(`/app/etna-comet-import` in the runtime image; without the variable,
`target/etna-signer/etna-comet-import`, which `just signer` builds). They log a height it marked as
`<launcher>_state_sync_height_marked`, and a failure as `<launcher>_state_sync_height_unchecked`,
after which CometBFT starts as stock would. They refuse to start CometBFT on stores reported as
`"missing_commit": true` and name the way out: keep the signer state, move `state.db` and
`blockstore.db` aside (on a validator also `data/etna-store-instance`, so that the rebuilt stores
get a fresh instance ID), and start again, so the node joins by state sync on fresh chain stores.
