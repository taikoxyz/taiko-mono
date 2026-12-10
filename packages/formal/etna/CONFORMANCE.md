# From finite models to implementation tests

This handoff is pinned to taiko-mono main
`adbfaf8f4b5997ba0a1b762aa5ca06bcac976a52` and the SPEC identity in
`source.json`. It maps the three finite claims to implementation obligations.
It adds no executable protocol coverage and makes no whole-protocol completion
claim. Read [COVERAGE.md](COVERAGE.md) for the actual finite bounds.

## Implementation availability

At this main commit, none of the three modeled interfaces has a matching
executable counterpart in this repository. This is a repository/commit boundary;
it says nothing about work in other branches or repositories.

The inspection covered the tracked contract and Go/Rust client source trees,
their tests and dependency manifests, rather than only filenames. Searches for
`EtnaStaking`, `onBlockStart`, `missBitmap`, `snapshotHeight`,
`snapshotTotalStake`, `recoveryGeneration`, `expectedC`, `chainDomain`,
`FinalizeBlock`, `ProcessProposal` and CometBFT/Tendermint dependencies found no
implementation outside documentation/formal artifacts. Nearby implementations
were then inspected for equivalent behavior:

| Selected interface | Required implementation consumer                                                                                                             | Status at the pinned main                                                                 |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| CommitteePipeline  | L2 staking lifecycle and block-start call; EL failure handling; parent-live miss ownership; ABCI validator updates applied by stock CometBFT | Unavailable here; no implementation conformance result.                                   |
| LandingRecovery    | Immutable Etna job builder/guest inputs; Inbox `land` and `recover`; full EL/Comet/FI checkpoint records                                     | Unavailable here; proof and authorization interfaces remain assumptions.                  |
| SignerAdmission    | Guarded signer with durable domain/HRS/floor state, session/process/store binding, own-finalized L1 trust and verified replay admission      | Unavailable here; the model's certificates have no verified concrete implementation here. |

Do not count these near-matches as implementations of the selected interfaces:

- [Inbox `init2`, `prove` and `_validateCommitment`](../../protocol/contracts/layer1/core/impl/Inbox.sol)
  operate on the earlier proposal interface. The finalized-prefix tests in
  [InboxProve.t.sol](../../protocol/test/layer1/core/inbox/InboxProve.t.sol)
  do not check Etna's per-height EL/Comet/FI cuts. The incident-recovery tests in
  [InboxInit2.t.sol](../../protocol/test/layer1/core/inbox/InboxInit2.t.sol)
  do not check Etna's generation/c/nonce/deadline interface.
- The [Go fixed-k signer](../../taiko-client/driver/signer/fixed_k_signer.go)
  and [Rust fixed-k signer](../../taiko-client-rs/crates/protocol/src/signer.rs)
  perform anchor-transaction signature arithmetic, without guarded consensus
  admission or durable HRS/floor/replay machinery.
- [EtnaSignalService](../../protocol/contracts/shared/signal/EtnaSignalService.sol)
  resolves bridge roots, stores checkpoints and verifies uncached signal proofs.
  Its six Etna tests in
  [SignalService.t.sol](../../protocol/test/shared/signal/SignalService.t.sol)
  exercise those behaviors and upgrade storage compatibility. Authorizing a
  syncer to write a root does not verify the syncer's landing/recovery decisions.

## First implementation checks

Reuse the existing normative [rule vectors](../../protocol/docs/etna/rules/vectors/)
and [ACCEPTANCE.md](../../protocol/docs/etna/ACCEPTANCE.md). These are test
requirements, not executable test results. The rows below select an initial
subset; they neither replace the full acceptance checklist nor add another
duplicate vector inventory. H and X are L2 heights; p/c/h are the proof origin,
execution-time checkpoint and terminal height.

| Scenario                                             | Existing vectors to reuse                                                                                                                                                                                                       | Required direct observation in the implementation                                                                                                                                                                                                                                                                                                                                                                                                          |
| ---------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Transaction X and delayed committee                  | [4.2](../../protocol/docs/etna/rules/vectors/4.2.md): STAKE-4.2-7.d; [4.3](../../protocol/docs/etna/rules/vectors/4.3.md): COMM-4.3-3.a, -13.a/b/d, -16.c                                                                       | Capture X's block-start snapshot, execute the transaction, and read X+1's snapshot. Inspect `FinalizeBlock` updates and actual H+1/H+2 commits; the transaction first changes X+3's signing set.                                                                                                                                                                                                                                                           |
| Failed block-start call                              | [4.3](../../protocol/docs/etna/rules/vectors/4.3.md): COMM-4.3-3a.c                                                                                                                                                             | With conforming staking transaction behavior, execute a valid block whose staking call fails. The stored snapshot remains at H-1; the returned update selects fallback for H+2 because that snapshot is stale. A mock snapshot alone does not test EL failure handling.                                                                                                                                                                                    |
| Faulty staking writes a fresh snapshot after failure | [4.3](../../protocol/docs/etna/rules/vectors/4.3.md): COMM-4.3-3a.i                                                                                                                                                             | Separately test a transaction that makes a faulty staking implementation write a valid fresh snapshot meeting the threshold. The candidate is usable: nodes/guests inspect stored words, not call success. This fault is outside CommitteePipeline's conforming snapshot-write premise; do not expect fallback here.                                                                                                                                       |
| Parent seat reuse and penalty/release/top-up         | [4.2](../../protocol/docs/etna/rules/vectors/4.2.md): STAKE-4.2-5.h/i, -6a.j; [4.1](../../protocol/docs/etna/rules/vectors/4.1.md): STAKE-4.1-14c.b/f/i, -16.c/f/g                                                              | Read parent post-state live key-to-seat words when deriving misses. Check the actual balance deduction before release, the stored block-start snapshot, and post-transaction live seats independently. A same-block top-up must not rewrite that snapshot.                                                                                                                                                                                                 |
| Captured job after competing landing                 | [6.1](../../protocol/docs/etna/rules/vectors/6.1.md): LAND-6.1-4.a, -11.b, -12.a; [6.2](../../protocol/docs/etna/rules/vectors/6.2.md): PROOF-6.2-8.b/c; [6.3](../../protocol/docs/etna/rules/vectors/6.3.md): BATCH-6.3-10.a/b | Capture a complete job/proof/blob payload for (p,h], then advance c strictly inside it. Submit the unchanged job. Observe full input retention, settlement only of (c,h], terminal identity/FI head and the actual-c parent record.                                                                                                                                                                                                                        |
| Same EL, different Comet identity at c               | [6.1](../../protocol/docs/etna/rules/vectors/6.1.md): LAND-6.1-8.b/c/d                                                                                                                                                          | Independently vary EL hash, Comet hash and FI cursor at the actual c. Reject each mismatch before accepting the suffix. In particular, equal EL hashes do not permit another Comet fork.                                                                                                                                                                                                                                                                   |
| Stale recovery, then new authorization               | [8.3](../../protocol/docs/etna/rules/vectors/8.3.md): RECOV-8.3-3.a-f, -7.a/b, -14.a/b, -16.a/b; [8.4](../../protocol/docs/etna/rules/vectors/8.4.md): RECOV-8.4-3.a/e, -4.a-c                                                  | For this selected history, use an empty FI-blanking list: authorize, land, reject the stale c, then reauthorize and recover. Assert rejected calls leave all protocol storage unchanged; accepted calls advance generation/nonce once, preserve checkpoint identity and FI cursor, and fix the new origin. Nonempty FI-blanking lists need separate atomicity tests under RECOV-8.3-16. Exercise each expected value and the deadline boundary separately. |
| Pending checkpoint and new session                   | [9](../../protocol/docs/etna/rules/vectors/9.md): SYNC-9-4.f, -6a.b-f/k, -10.f/g/h, -11.a-e                                                                                                                                     | Keep durable HRS/floor across reconnect, revoke session trust and hold signing while the own-finalized target comparison is pending. Observe explicit refusals and unchanged durable state for ineligible requests; successful trust is specific to the new session/domain/height.                                                                                                                                                                         |
| Lost reply, replay and rebuilt stores                | [8.2](../../protocol/docs/etna/rules/vectors/8.2.md): RECOV-8.2-2.c/e/g, -4.a/b/d; [9](../../protocol/docs/etna/rules/vectors/9.md): SYNC-9-13.e/f, -14.a/b                                                                     | Crash after durable signature storage but before reply. Verify identical-HRS retry and conflicting-byte rejection. Distinguish eligible same-store replay from rebuilt-store fencing; authenticate the generation through the node's own finalized view. Inspect stock WAL/replay and persistence, rather than supplying a trusted Boolean certificate.                                                                                                    |

Acceptance cross-references: committee behavior is in section 1 item 7,
section 2 items 1 and 7-8, and section 3. Landing/recovery is in section 1
items 4-5 and section 2 items 2-4. Signer behavior is in section 2 item 4
and its WAL/crash/replay bullets, plus section 7 items 6-7. In particular,
section 2 requires finalized real two-proof settlement; host checks or
post-recovery block production cannot replace it.

## Current-source obligations outside the models

CometBFT v0.40.1's clock behavior needs its own native test:
[CONS-3.4-12.g](../../protocol/docs/etna/rules/vectors/3.4.md) uses two
equal-power precommits with distinct timestamps. The proposer chooses the later
timestamp, while validation accepts either median. The finite models compute
neither median nor local-clock validation.

The current acceptance and switch guidance also requires a usable tip-commit
RPC and landing through the last provable height before handover/recovery.
The independent models do not establish that operational composition, a stock
signer restart/timeout bound, WAL rotation/repair, process attribution or a
deployed executable's identity. These remain separate implementation/runtime
obligations.

The selected `native_comet/` lane calls the actual v0.40.1 update and median
operations with public structural inputs. Its source is pinned separately from
the TLA evidence. It does not call any Etna consumer, validate signed commits,
exercise local-clock tolerance or verify the rest of the operational obligations
above. The Etna implementation rows remain open even when this lane passes.

## Evidence required to close a row

For each available consumer, record its repository, exact source revision,
entry point, test name and actual configuration; the pre-state/input and
post-state or refusal observed; and retained raw output. Run the permitted
history and a focused regression for the fault it is meant to detect. A model
control, a markdown vector checker or a green unrelated test does not close an
implementation row.

Start with the landing/recovery rows once that Inbox and its job/guest inputs
are available: they connect immutable proving work to execution-time L1 state.
Then check the committee pipeline across staking, EL and ABCI, followed by the
signer certificates against actual stores, processes and stock replay. Preserve
all unavailable rows as open dependencies until their concrete consumers exist.
