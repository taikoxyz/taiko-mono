# Etna: three reviewable finite interface checks

Start with the [review walkthrough](REVIEW_GUIDE.md), then inspect
the [claim and limitation table](COVERAGE.md) and
[implementation conformance handoff](CONFORMANCE.md). This package checks selected Etna
interfaces at explicit finite bounds. It is not a whole-protocol proof or a
certification of contracts, clients, guests, signatures or CometBFT replay.

## Authority and historical evidence

The source is `packages/protocol/docs/etna/SPEC.md` at main
`adbfaf8f4b5997ba0a1b762aa5ca06bcac976a52`, SHA-256
`0d7557ac484ac267c987c1b2ea2ff975653c97c1c9af926edd59b541a50c9c8e`.
`source.json` records this identity and the exact case inventory. The gate rejects
different SPEC bytes before running TLC. A source change requires a reviewed
correspondence update; changing the hash alone does not establish correspondence.

The [source refresh review](COVERAGE.md#source-refresh-2026-12-09) records the
CometBFT v0.40.1 change and the unchanged scope of these interface models.
Earlier receipts retain their original SPEC identity. The version update does
not establish that a real v0.40.1 node implements the assumed interfaces.

PR [#22387](https://github.com/taikoxyz/taiko-mono/pull/22387) remains historical
evidence with its original source pins and larger experiments. Nothing here
relabels that evidence, completes its twelve inconclusive Free searches, or
restarts its paused hourly monitor. The three modules below have separate state
spaces; passing them separately does not establish their composition.

## Review order

1. `LandingRecovery.tla`: immutable proof jobs, execution-time interior checkpoint
   cuts, competing landing and stale recovery authorization. Begin here.
2. `CommitteePipeline.tla`: live seats, block-start snapshot and delayed committee
   updates, fallback, penalties and seat reuse at a small monetary instance.
3. `SignerAdmission.tla`: durable signing/fencing state versus volatile sessions
   and own-L1 trust; validated replay is an external interface premise.
4. `configs/`: what TLC actually checks. The two comment headers distinguish
   normal safety, fault sensitivity and existential witnesses.
5. `check.py` and `tests/test_check.py`: evidence acceptance, not protocol logic.

## Reproduce

Use an existing Java 17+ executable, Python 3.11+ and the official TLA+ tools
1.7.4 jar. The expected jar SHA-256 is
`936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`.
The runner installs or downloads nothing. Set `PYTHON`, `JAVA`, `TLA2TOOLS_JAR`
and `EVIDENCE_DIR` to your existing managed tools and a fresh output location
outside Git. From the repository root:

```sh
"$PYTHON" -I -S -B -m unittest discover -s packages/formal/etna/tests -v
"$PYTHON" -I -S -B packages/formal/etna/check.py \
  --java "$JAVA" --tlc-jar "$TLA2TOOLS_JAR" \
  --output-dir "$EVIDENCE_DIR"
```

Add `--case <CFG filename without .cfg>` for a selected example. A selected run
is marked as partial in its receipt and cannot substitute for the complete bank.
Every case uses one worker, seed 1, 512 MiB heap and a 45-second deadline. Finite
domains are declared in the model headers/definitions; each CFG selects a fault
mode and the actual enabled property. The wrapper disables TLC's
deadlock check because these bounded safety products intentionally terminate;
that setting is not a liveness result.

The runner copies the executed modules/configurations, source profile, SPEC and
jar into one unique evidence directory. It executes those copies with a minimal
environment, records their hashes, and retains per-case `tlc.log` files plus
`receipt.json`. Inspect the originals in that directory, not only the final line
printed by the wrapper. No real signing, network or chain operation is performed.

## Reading outcomes

| Receipt outcome     | Meaning                                                                                                |
| ------------------- | ------------------------------------------------------------------------------------------------------ |
| `PASS`              | Normal TLC graph exhausted without violating the enabled properties, at this finite instance.          |
| `CONTROL_CONFIRMED` | A deliberate fault violated the exact named invariant; this is sensitivity evidence.                   |
| `WITNESS_FOUND`     | A reachability-denial invariant was disproved, establishing one permitted history.                     |
| `INCONCLUSIVE`      | Deadline expired; the case is incomplete and the gate fails.                                           |
| `ERROR`             | Wrong property, nonmatching exit code, parser/tool error, or incomplete normal output; the gate fails. |

A witness is not a universal progress theorem. A control does not establish
protocol correctness. Even an exhausted graph requires review of its source
mapping, abstractions, assumptions and excluded inputs. The next implementation
step is conformance against the same claims and vectors, not increasing a
percentage based on the number of models or passing cases.

## Selected native CometBFT prerequisites

`native_comet/` separately checks the official v0.40.1 source: real validator
updates apply at H+2, and proposing uses the strict weighted median while
validation accepts strict or legacy time. Its small forwarding bridge runs only
in a disposable source copy. LastCommit verification is deliberately skipped in the time check, including
signatures, quorum/count and expected commit height/BlockID checks. Structural
`Block.ValidateBasic` and header/time checks remain; no key generation or signing
takes place. These are upstream
dependency contracts, not Etna staking/ABCI/EL or guarded-signer conformance.
Fixtures use public Ed25519 points for these generic operations; they do not
test Etna's secp256k1eth encoding. The nil/absent-vote fixture does not claim
to form a quorum-valid commit.

Use Linux with working user/mount/network/PID namespaces, existing Go 1.25+
and the managed Python 3.11+. Set `NATIVE_GO`, `PYTHON`, `MODULE_CACHE`,
`DOWNLOAD_DIR` and `NATIVE_EVIDENCE_DIR` to your existing tool and fresh locations
outside Git. Prepare dependencies separately, without executing upstream code:

```sh
mkdir -p "$DOWNLOAD_DIR"
cp packages/formal/etna/native_comet/go.mod packages/formal/etna/native_comet/go.sum "$DOWNLOAD_DIR/"
(
  cd "$DOWNLOAD_DIR"
  env GOTOOLCHAIN=local GOENV=off GOWORK=off GOMODCACHE="$MODULE_CACHE" \
    GOPATH="$DOWNLOAD_DIR/gopath" GOCACHE="$DOWNLOAD_DIR/download-cache" \
    GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org \
    "$NATIVE_GO" mod download
)
"$PYTHON" -I -S -B packages/formal/etna/native_comet/test_run.py
"$PYTHON" -I -S -B packages/formal/etna/native_comet/run.py \
  --go "$NATIVE_GO" \
  --module-zip "$MODULE_CACHE/cache/download/github.com/cometbft/cometbft/@v/v0.40.1.zip" \
  --module-cache "$MODULE_CACHE" --output-dir "$NATIVE_EVIDENCE_DIR"
```

The runner installs/downloads nothing, verifies the upstream ZIP, and executes
offline in a private namespace with read-only source/dependencies and no host
home or original Git metadata. It verifies the prepared module cache, records
raw Go JSON, and checks three isolated source faults plus each same-copy
restoration. A compile error, timeout, skipped/missing test or wrong assertion
does not satisfy a fault control. Unavailable isolation fails the run.

Review `native_test.go` first: its expected sets and times are literals. Then
read the forwarding bridge and the named upstream functions. Finally inspect
each raw Go log and source restoration in the receipt. In the median fixture,
110 and 120 seconds are both accepted, 120 is proposed, and 115 must be rejected
specifically as an invalid block time. This is an observable dependency rule,
not a theorem about the Etna protocol.

## Selected Inbox implementation replay

`inbox_conformance/` executes a standalone synthetic fixture on the actual
Inbox/SignalService source at contracts PR #22286 revision
`d543d2f16946be91a1989953edc6f36688f498d9`. Read its
[test source](inbox_conformance/test/InboxConformance.t.sol) and
[qualified observations](COVERAGE.md#selected-inbox-implementation-replay).
The verifier is an explicit statement-bound double and blob hashes are synthetic;
this does not generate or verify real proofs or run an L1 node.

Use the public preparation steps in
[the Inbox workflow](../../../.github/workflows/formal-etna-inbox--test.yml)
to obtain the exact protocol source, four dependency archives, Linux amd64
Foundry 1.4.2 and Solidity 0.8.30 binaries. No package hooks or installer are run.
Set `INBOX_PROTOCOL` to that checkout's `packages/protocol/contracts`,
`INBOX_DEPS` to the prepared dependency root, `INBOX_FORGE`/`INBOX_SOLC` to the
verified tools, and `INBOX_EVIDENCE` to a fresh output directory outside Git:

```sh
"$PYTHON" -I -S -B packages/formal/etna/inbox_conformance/test_run.py
"$PYTHON" -I -S -B packages/formal/etna/inbox_conformance/run.py \
  --protocol "$INBOX_PROTOCOL" --deps "$INBOX_DEPS" \
  --forge "$INBOX_FORGE" --solc "$INBOX_SOLC" --output "$INBOX_EVIDENCE"
```

Execution uses the shared namespace launcher with read-only source/tool mounts,
no inherited host environment or home, FFI disabled, and no network/fork/key
operation. Read `receipt.json`, copied `inputs`, version logs and raw Foundry
JSON. The five-case inventory must be complete and successful. Inspect the
actual `RefusalObserved` events and storage comparisons: invalid recovery inputs
have no persistent writes; downstream failure reaches and reverts actual Inbox
writes. Neither result closes external DAO authorization or client/prover pairing.
