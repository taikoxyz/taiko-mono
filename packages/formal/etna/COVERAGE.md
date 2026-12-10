# Closure scope and evidence boundaries

The authority is the main-branch commit and exact SPEC bytes pinned in
`source.json`. Here, "closure" means delivery of three finite interface checks;
it does not mean completion of the entire Etna protocol or every objective in
the historical PR. The models, CFGs, raw TLC results and independent reviews
jointly provide evidence. This table is not itself a proof.

## Source correspondence

| Selected claim                                                                                                                                                                                  | SPEC rules                                                                   | Model               | Explicit external premises                                                                                                                                                                                                                          |
| ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- | ------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The block-start snapshot precedes that block's transactions; H determines H+2, and a transaction in X first affects X+3                                                                         | STAKE-4.2-4..7; COMM-4.3-1/3/13                                              | `CommitteePipeline` | L1 anchor inputs are authenticated; stock CometBFT applies the supplied validator updates.                                                                                                                                                          |
| With conforming staking writes, a failed call retains the old snapshot and selects fallback; misses use the parent's live seats, penalties precede release, and a top-up can reacquire a seat   | CONS-3.4-7a; STAKE-4.1-13b/14a/14c/16; STAKE-4.2-5/6/6a; COMM-4.3-3a/8b/9/16 | `CommitteePipeline` | A small integer stake/power instance with conforming staking snapshot writes; arbitrary faulty-contract writes, signature propagation and voting rounds are excluded. Missing-signature inputs must satisfy the power threshold for a valid commit. |
| A captured job retains its original full range after a competing landing; its interior cut at actual c must match EL, Comet and FI identity                                                     | LAND-6.1-2..13; PROOF-6.2-8..10; BATCH-6.3-8..14                             | `LandingRecovery`   | Proofs, full data and identity authentication are trusted interfaces; hashing and actual guests are not verified.                                                                                                                                   |
| Recovery checks generation/c/nonce/deadline/authorized arguments at execution; authorization does not freeze landing, and successful recovery preserves the checkpoint and fixes the new origin | RECOV-8.3-3/7..19; RECOV-8.4-3/4                                             | `LandingRecovery`   | DAO authorization and payload validity are premises. EVM revert, list validation and reentrancy implementations are outside this small model.                                                                                                       |
| Restart preserves durable anti-double-sign state; pending trust or lost continuity closes admission; the new generation is authenticated through the node's own finalized L1 view               | RECOV-8.2-1..6; SYNC-9-4..14; START-10-6                                     | `SignerAdmission`   | WAL, predecessor and restored-state verification are explicit external certificate interfaces. Stock replay, RPC/process attribution and authentication implementations are not verified.                                                           |

## Acceptance criteria

- Every `normal` configuration must exhaust its graph. Read the enabled property
  in the CFG and the finite domains in the model definitions.
- A `control` must violate its specified invariant. Another error cannot replace
  the expected counterexample.
- A `witness` needs a nonempty legitimate history, so disabling every operation
  cannot silently satisfy the intended acceptance condition.
- Independent readers inspect raw traces, normal results and repaired results,
  rather than relying only on the wrapper's green summary.
- Passing the selected bank applies only to these three independent models. No
  refinement argument for their composition has been established.

## Measured results

### Original source run

The original source was main `5d4f33e88b8843d208172077f93d24ff46d7f852`,
SPEC SHA-256 `9e9c6b0ac263b34ece41eb2bb04bde46b3f696cc814216eb72055ee60a1d8b91`.
All 21 configurations ran with Java 17, pinned TLC 1.7.4, one worker, seed 1,
a 512 MiB heap and a 45-second deadline per case. The independent verifier and
reviewer separately checked 26 input hashes, normal logs and raw witnesses.
The 12 wrapper regressions also passed.

| Normal configuration | Generated / distinct states | States left on queue | Local duration |
| -------------------- | --------------------------- | -------------------- | -------------- |
| CommitteePipeline    | 198,344 / 70,130            | 0                    | 4.718 s        |
| LandingRecovery      | 1,639,813 / 199,269         | 0                    | 18.852 s       |
| SignerAdmission      | 783,731 / 220,688           | 0                    | 8.160 s        |

Another 11 controls violated their specified properties, and seven witnesses
reached their target histories. These categories are counted separately;
witnesses and fault controls are not additional normal-graph proofs. Durations
measure this machine's finite searches, not protocol latency or production
capacity.

Complete local receipt SHA-256:
`9625e6cefbba27d3a61b6bc8cb10e7748660b22cad9f13c523aca53d7728ff52`.
Independent literal-fault replay summary SHA-256:
`e47393184c2b2459c894a586f8af6de9f8f60321bee82b44188431022ed8fead`.
CI produces a separate receipt with its own timings, so its JSON hash need not
match the local receipt. Compare the actual source/model/CFG/tool input hashes.

The first published commit, `4dcb87a0`, passed its
[hosted CI](https://github.com/taikoxyz/taiko-mono/actions/runs/47288251260).
The official artifact's download digest was checked; its 21 raw outcomes and
26 input hashes match both the commit and the local execution. This result
remains limited to the finite scope declared here.

### Source refresh (2026-12-09)

The current source is main `adbfaf8f4b5997ba0a1b762aa5ca06bcac976a52`,
SPEC SHA-256 `0d7557ac484ac267c987c1b2ea2ff975653c97c1c9af926edd59b541a50c9c8e`.
The original source and receipts above remain historical; this refresh does not
rewrite them. The old profile rejected the new SPEC with a digest mismatch
before invoking Java.

An independent source review compared both SPEC versions with all three models
and the 21 CFGs. The substantive SPEC changes concern `CONS-3.4-12`, the Comet
header Time table and `LIMIT-12-35`: v0.40.1 proposes with a strict weighted
median and validates either the strict or legacy median. The other changed rule
segments replace the stock version or upstream source links.

| Model             | Correspondence after the source change                                                                                                         | What this refresh does not establish                                                                                                                        |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| CommitteePipeline | Block-start snapshots, parent-live miss ownership, penalties, fallback and H+2/X+3 rules are unchanged.                                        | Valid-commit inputs are assumed; real clock/median behavior and validator-update application are not exercised.                                             |
| LandingRecovery   | Full captured jobs, actual-c identity, suffix settlement and execution-time recovery checks are unchanged.                                     | The bounded deadline clock is an authorization input, not a model of Comet time, guest execution or EVM revert.                                             |
| SignerAdmission   | Per-session trust, durable HRS/floor and own-finalized origin/checkpoint admission rules are unchanged; stock-version references were updated. | Process/store authentication, handover and stock WAL replay remain external certificates. A version substitution is not verification of those certificates. |

No model, CFG, runner, regression test or workflow behavior changes in this
refresh. Native v0.40.0 observations do not qualify v0.40.1 behavior. The
[conformance handoff](CONFORMANCE.md) identifies the real implementations and
observations still required.

The 13 literal source-edit experiments described below retain their original
source profile; this refresh does not rerun them. The unchanged bank's 11 CFG
fault controls are rerun under the new profile and reported separately.

The independent current-source run completed all 21 configurations: three normal
graphs exhausted with the same generated/distinct counts shown above and empty
queues, 11 controls violated their exact named properties, and seven witnesses
reached their histories. There were no timeouts or unexpected errors. All 12
runner regressions passed. The 26 receipt input hashes match the executed copy
and the refreshed package; the copied SPEC and jar match their pins. All 27
model/CFG/runner/test/workflow files are byte-identical to `bbb4af6c0`.

Current-source local receipt SHA-256:
`aaf1e60a10ae90445a069bfcda76153fc431f37da9c8cd22647ac1e88def8306`.
The earlier sandbox run failed on TLC's local RMI socket and is retained as
ERROR evidence. The successful offline run used the same copied inputs with
permission for that local socket. Neither run executes a native Etna consumer.

## Finite instances and review-discovered blind spots

| Model             | Actual scope                                                                                                                                                                                          |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| CommitteePipeline | Seven blocks, two seats, three keys, at most two successful lifecycle transactions; initial A12/B4; missLimit=2, releaseLimit=4, penalty ceil(stake/4); fixed fallback and three threshold branches.  |
| LandingRecovery   | Heights 0..3, one captured job, one competing landing, one recovery; two Comet branches with identical EL labels; small nonce/time domains, reauthorization, and the representative FI cursor=i path. |
| SignerAdmission   | Two generations, two heights, two representative ordered HRS markers per height, two fresh signatures, two sessions and one new checkpoint; certificate implementations are external premises.        |

The original signer normal graph with twelve HRS markers did not finish within
45 seconds. Its raw log remains INCONCLUSIVE. The four-marker instance uses no
VIEW and fixes no event order; it does not retrospectively complete that graph.
No small-domain lifting theorem for general proposal/round/step semantics is
claimed.

After the initial bank was green, independent review still found insufficient
post-state observation. The independent verifier reproduced four errors that
exhausted their normal graphs with PASS: incrementing nonce/generation on a
rejected recovery, and retaining the old head or writing the wrong current
identity on landing. Those old receipts are retained as evidence of an inadequate
verification design. The assertions were repaired and the raw counterexamples
checked again.

The final replay applied 13 isolated literal guard/write changes, including
those four, omitted penalty deductions, the wrong origin generation, incorrect
landing parent/suffix, early committee updates and admission using a shared
generation. Every change violated `Safety` with TLC exit 12 under the unchanged
normal CFG, making the normal gate fail. Parser errors and timeouts were not
accepted as substitutes. These experiments establish check sensitivity; they do
not establish new defects in the actual protocol.

Review also found a legitimate behavior excluded by the model: an unused domain
should permit consecutive increasing HRS signatures at the same height on its
second connection. The added twenty-first configuration, a witness, actually
executes `Connect -> Disconnect -> Connect -> GrantTrust -> rank1 -> rank2`,
without relying on the first connection or replay admission. Both the source and
actual trace were independently reviewed.

## Treatment of historical work

| Existing evidence                                                               | Treatment in this delivery                                                                                                |
| ------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| Models, native receipts and controls in PR #22387 tied to earlier SPEC versions | Retain their original version qualification as historical evidence; they are not automatically requalified for this SPEC. |
| Twelve Free safety searches, 0/12 exhausted                                     | The original objective remains OPEN/INCONCLUSIVE; these small models do not close it.                                     |
| Fourteen runtime WAITING items and nineteen historical INCONCLUSIVE items       | Preserve their individual scopes; do not convert them into a completion percentage.                                       |
| Earlier whole-protocol progress estimate                                        | Not an acceptance criterion for this delivery.                                                                            |

## Remaining open obligations

### Selected native dependency checks

The separate `native_comet/` lane executes official CometBFT v0.40.1 source,
commit `22a34944f1b94d090d8a485433716cea8029a596`. Its upstream module ZIP is
SHA-256 `07ce788725a4cf39f4a0721c1bf12fb3c7a897b12c78cfb023e20796a2c3ec39`.
A forwarding bridge exposes real `updateState` and `validateBlock` in a
disposable copy. Tests also call real `MakeGenesisState`, `State.MakeBlock`,
`MedianTime` and `MedianTimeLegacy`.

- `TestValidatorUpdateDelay`: eight literal state transitions at initial heights
  1 and 11 check Last/current/next members and powers and change-height metadata,
  including replacement and adjacent updates. This checks the generic H+2
  transition, not Etna's production of the update or arbitrary proposer priority.
- `TestStrictMedianProposal`: equal-power commit records at 110/120 seconds
  distinguish strict and legacy medians and require the proposer to choose 120.
- `TestCompatibleMedianValidation`: the real structural/time validation path
  accepts 110 and 120 and rejects 115 specifically as invalid block time. The
  `LastValidators.VerifyCommit` call is bypassed, including signature, quorum,
  count and expected commit height/BlockID checks; no executor cache is used.
- `TestMedianExcludesNonCommitVotes`: a high-power nil vote and an absent record
  do not affect the median. These structural records do not form a quorum-valid
  signed commit.

Fixtures use public Ed25519 points; no key generation or signing occurs. The
lane does not test Etna's secp256k1eth encoding. It runs offline in namespaces
that hide host home/Git and bind source, SDK and verified dependency cache
read-only. The receipt binds executed inputs, raw Go results, tool identities
and source restorations. `profile_source_commit` is the common profile's
declaration; the runner enforces SPEC identity by its exact content hash, not a
runtime Git-lineage check.

The independent run on Go 1.27.4 completed seven native suites: the four-test
baseline passed, each of three isolated source edits failed only its intended
assertion, and the four-test suite passed after each restoration in the same
copied source directory. The controls separately activate validators early,
propose the legacy median, and reject legacy time in validation. Eight Python
gate regressions passed. All 1,660 upstream/bridge files and each mutation and
restoration were independently compared with the official ZIP and bridge.
The audit also checked 17 input hashes, 22 raw log hashes and 35 used module sums;
a deliberately modified extracted dependency was refused before tests ran.

Independent native receipt SHA-256:
`b5ceec902437c2b3b26af6c86f28c723d7a60f0311914352d0efdfbe23006f5e`.
These native suites are separate from the 21 finite TLC outcomes. They neither
expand the finite graphs nor turn an upstream dependency check into an Etna
implementation result.

### Protocol obligations still open

Full conformance of actual contracts, ABCI/client, EL and guests to these interfaces;
sign bytes and cryptography; full WAL replay and process/session authentication;
arbitrary-amount rounding and the complete staking lifecycle; dynamic fallback
sets and arbitrary committee sizes; all FI paths and resource budgets; freely
composing multiple jobs, generations, anchor lag and all modules; and unbounded
liveness under explicit fairness and availability premises. Finite witnesses,
CI and these small instances do not close those obligations.

Finding no counterexample under the stated trust premises does not prove that
the protocol has no defects. A fault violating a model property does not by
itself identify a defect in the actual protocol.

## Selected Inbox implementation replay

The main-branch availability result remains qualified to its original revision.
The separate `inbox_conformance/` lane targets unmerged contracts PR #22286 at
`d543d2f16946be91a1989953edc6f36688f498d9`. Its branch SPEC differs from this
package only in the reviewed clock/median passages; the selected land/recover
rules are unchanged. The fixture compiles the actual 20-file protocol import
closure and 44 public dependency files, with exact hashes, Foundry 1.4.2 and
Solidity 0.8.30/Osaka. It does not reuse older client fixture bytecode.

The independent execution passed these five exact synthetic scenarios:

| Test                                    | Direct observation                                                                                                                                                                                                                                                                                                                 |
| --------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `testOverlapPreservesStatement`         | A captured `(0,3]` call survives competing landing to c=1; original calldata, statement, proof and ordered blob-hash inputs reach the real Inbox. The final landing records parent=1, terminal EL/Comet/FI identity and the actual SignalService root. Truncated/reversed blob-hash lists cannot satisfy the registered statement. |
| `testFrontierIdentity`                  | EL, Comet and FI cursor mismatches at c independently return `FrontierLeafMismatch`, with no verifier call.                                                                                                                                                                                                                        |
| `testRecoveryCoordinatesAndOrigin`      | Live coordinate/nonce/deadline refusals and inclusive-deadline success; after successful recovery to g=1, an isolated old-g=0 request also fails. Checkpoint/FI/SignalService state and old origin persist, and the new origin binds current c/time/block.                                                                         |
| `testRecoveryListAndRulesAtomicity`     | Three invalid FI/rules requests leave the 642-word fixture storage projection unchanged, including both words of all three FI entries; traces show zero persistent Inbox writes.                                                                                                                                                   |
| `testCheckpointFailureRollsBackLanding` | A synthetic zero-root statement admitted only by the verifier double reaches real SignalService rejection. The trace records eight reverted Inbox writes, including the checkpoint-height update, and an unchanged fixture fingerprint.                                                                                            |

An independent audit checked all 70 input hashes, six raw log hashes, the
64-file import closure, exact tool binaries and the 608-byte statement against
the actual verifier calls. A source digest mismatch was refused before Foundry.
Three Inbox gate regression groups and eight native gate regressions passed;
the existing CometBFT normal/control/restoration bank passed after sharing its
namespace launcher. An independent reviewer found and rechecked the added
old-generation refusal; the original fixture tested only a future generation.

Independent Inbox receipt SHA-256:
`a8629cf77aa08bfc9d6a0a141620dc9147a87891dd2f7c3310de5c21033c80c8`.
The fixture projection is explicit, not a proof about arbitrary EVM storage or
all transaction histories. Proof soundness, full blob data/KZG/DA, exact DAO
authorization of calldata and current-head contract/client pairing remain open.
The [implementation handoff](CONFORMANCE.md#unmerged-implementation-snapshots)
separates the source mappings and restricted real-backend FI profile.
