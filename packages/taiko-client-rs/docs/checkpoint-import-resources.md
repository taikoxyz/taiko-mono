# Local checkpoint import resource acceptance

These are engineering acceptance limits for the reproducible local fixture,
chosen before measurement. They are not a deployment, snapshot download or
production launch budget. Import must retain the complete required window even
if it exceeds a limit; exceeding a limit fails the experiment rather than
shortening history.

The measured pipeline must use the actual Rust `authenticate_import` and the
pinned install-only stock and EL helpers on the same genuinely signed original
bytes, as `abci-import import` runs them.
Fixture generation/build are timed separately. Account-state verification has
separate native-provider tests; a synthetic native consensus fixture does not
represent a large deployed EL state.

| Per-profile local limit                                                                      | Threshold   |
| -------------------------------------------------------------------------------------------- | ----------- |
| Rust window authentication, writing the stock dir and the EL manifest                        | 600 seconds |
| Stock installation and reopen                                                                | 600 seconds |
| Native EL helper installation (copy, verification and install) of the full U + 1 header tail | 600 seconds |
| Peak resident memory for each verifier process                                               | 2 GiB       |
| Complete input, staging and installed stock and EL data combined                             | 4 GiB       |

## Reproduce

From `packages/taiko-client-rs` run `just checkpoint-import-resources`. The recipe builds the pinned helper binaries and the optimized lander test executable before measuring. It runs natively on Linux and macOS with Python 3.11+ and a local filesystem. Each profile uses a private temporary directory. Each native phase is a separate process. The harness captures elapsed time, user/system CPU and maximum RSS with `wait4`, samples logical and allocated disk bytes every 200 ms, and checks both helpers' receipts against the authenticated window, state and header range. No network archive downloads occur.

The source generator models a settled generation-zero prefix rather than executing that prefix. It constructs the original genesis witness and actual authenticated L1 MPT trees. Each raw native frame has one original envelope, a full stock part-set ID, a native authorized low-S recoverable secp256k1eth precommit, the actual predecessor commit and a single-validator set. The commit vote time is the successor header's time. The generator writes the frames to the package's JSONL stream without retaining the whole array, and the package's EL header at w to its `execution_headers.jsonl`. As in `abci-import import`, the Rust authentication writes the stock dir (`blocks.jsonl`, `genesis.json`, `validator-state.bin`) from exactly the frames it verifies, and the stock helper reads only that. The boundary supplies only an EL header and a Comet header at w in addition to the original genesis. The inherited leading checkpoint is below w and is proven on L1. Its EL body, consensus block, commit and validator set are unavailable to the importer.

The Docker scenario `checkpoint_import_latest_full_node_restarts_forced_skips_and_retries` SIGKILLs `import` once its EL install has started. Its `checkpoint_crash seconds_to_quiescence` line reports how long the surviving EL helper kept `ROOT/import.lock`, and its `checkpoint_cli` lines time the rerun and the idempotent third run.

The measurement covers pinned verifier, stock and EL installation costs plus a real small-account-state baseline. It excludes Internet download latency, full-size production state, large committees, worst-case evidence/witness bytes, production archive operations, proof guests, and production capacity/availability commitments. The long fixture measures the shared importer primitives. The separate public CLI tests exercise the root lock, atomic publication, ordinary restart, signer authorization and peer continuation.
