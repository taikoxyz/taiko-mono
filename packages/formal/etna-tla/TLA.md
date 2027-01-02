# Etna consensus transitions in TLA+

[Etna.tla](Etna.tla) defines one `Init`, `Next` and `Spec`. Each top-level
configuration checks `Safety`, `Order` and `Progress` with different inputs.
[JoinRefresh](#trust-between-commits) also checks when replay must
finish after the last clean restart.
Most runs start with height 41 applied and cover heights 42 through 44.
Most fixtures begin with A's key installed. StateSync, HaltedJoin,
JoinRefresh and ProposerRestore start A with empty app and CometBFT stores and join that history.
The consensus scenarios share the same [signing rules](Signer.tla). A new process
checks trust before installing its key. A running validator can keep
signing while it verifies a newer checkpoint.
Progress can stop earlier if a required input never arrives or the
remaining voters cannot form a quorum.

## Run and review

Use Python 3.10+ and Java 17 on `PATH`. Set `TLA2TOOLS_JAR` to the path of the
[TLC 2.19 tools jar](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4).
From this directory run

```sh
python3 check.py "$TLA2TOOLS_JAR" --modules-only
python3 check.py "$TLA2TOOLS_JAR" --scenario Anchor --traces
python3 check.py "$TLA2TOOLS_JAR"
```

The first command uses SANY to check every alignment module against the
shared model. For example, an operator added to the model can conflict
with a name in a trace module even when the model runs on its own. This
check covers parsing and semantic analysis. Run the comparisons below
to check behavior. The second command prints the Anchor traces. The
third checks the modules and runs every scenario.

To review one decision across the implementation, follow
[mode 7 over the ABCI socket](#when-do-the-app-and-comet-stores-agree).
The [app comparison](#which-block-does-the-app-commit-after-waiting)
also covers a different decided block. The
[queue comparison](#does-the-first-vote-stay-in-the-waiting-round)
checks the order of votes and timeouts. The
[two-validator comparison](#can-a-still-vote-for-y-after-b-applies-it)
shows why the decision and the local view of it are separate. Follow A's
[delayed signature](#which-signatures-count-for-the-next-block) into the
[staking contract](#does-one-miss-change-the-bond-or-the-snapshot).
For a single source of both voting power and seat ownership, start with
[the committee at 130](#which-seat-does-the-client-charge-after-a-replacement).

For each scenario the runner first requires a clean TLC run with deadlock detection,
`Safety` (allowed states), `Order` (allowed transitions) and `Progress`
(conditional liveness). It then negates each reachability target in a
separate run. Only the named invariant violation counts as a witness.
A different failure or an unreachable target fails the check.
RosterProgress checks both orders of voting across two further heights.
Its main run allows 3,600 seconds and a 1,536 MiB Java heap for the
temporal graph. All other runs use a 256 MiB heap. StateSync allows 900 seconds.
RosterLimit, ProposerRestore, JoinRefresh, Backpressure,
SnapshotBoundary, SnapshotReplay, SnapshotRelease, StakeSwitch,
SeatTurnover, SeatRefresh, MissEligibility, MissRelease, MissReturn and MissRetry have
240 seconds for their main runs.
Other runs, including each witness, have a 60-second timeout.

### Scenario index

The last column links to one comparison for each model question. Each runner
selects a subset of histories. See [coverage and open work](COVERAGE.md) for
how to read indirect comparisons and the two directions of replay.

| Scenario                                     | Inputs and question                                                                          | Traces to start with                                       | Example runner                                                   |
| -------------------------------------------- | -------------------------------------------------------------------------------------------- | ---------------------------------------------------------- | ---------------------------------------------------------------- |
| [ProposalWait](ProposalWait.cfg)             | Can A process queued votes or move to round 1 while its EL is unavailable?                   | `NoLateResume`, `NoThirdPause`                             | [`wait_vote`](alignment/wait_vote.py)                            |
| [RosterWait](RosterWait.cfg)                 | How far can B advance with the same committee while A is waiting?                            | `NoThreeAhead`, `NoBothNeeded`                             | [`wait_wire --staking`](alignment/wait_wire.py)                  |
| [RosterLimit](RosterLimit.cfg)               | After A catches up, when can both nodes accept its next unsigned proposal?                   | `NoRosterIncluded`, `NoRosterFinal`                        | [`wait_wire --staking`](alignment/wait_wire.py)                  |
| [RosterProgress](RosterProgress.cfg)         | Which votes and commits follow two successive landings after catch-up?                       | `NoSignedBeforePoll`, `NoIndependentDecision`              | [`wait_wire --staking`](alignment/wait_wire.py)                  |
| [FallbackKeys](FallbackKeys.cfg)             | When does A need a new key list before it can vote or apply X?                               | `NoListThird`, `NoListCold`, `NoListCandidate`             | [`client`](alignment/client.py)                                  |
| [FallbackHandover](FallbackHandover.cfg)     | After restarting at 44, which call needs the list when the candidate at 45 is unusable?      | `NoPeerListWait`, `NoDecidedListWait`                      | [`client`](alignment/client.py)                                  |
| [CommitteeRotation](CommitteeRotation.cfg)   | Which sets sign 44–49 if Commit at 45 is interrupted or the candidate returns?               | `NoExactTwoThirds`, `NoLiveRotation`                       | [`rotation`](alignment/rotation.py)                              |
| [SnapshotBoundary](SnapshotBoundary.cfg)     | When does a late full store make registrations visible to the committee?                     | `NoNextStore`, `NoStaleAgain`                              | [`snapshot`](alignment/snapshot.py)                              |
| [SnapshotReplay](SnapshotReplay.cfg)         | Does either Commit interruption at 128 change who can resume after the pause at 136?         | `NoLiveRelease`, `NoSavedRelease`                          | [`snapshot`](alignment/snapshot.py)                              |
| [SnapshotRelease](SnapshotRelease.cfg)       | Does a restart at 137 preserve the checkpoint and the limit through the next landing?        | `NoPendingAnchor`, `NoPersistedAnchor`                     | [`snapshot`](alignment/snapshot.py)                              |
| [StakeSwitch](StakeSwitch.cfg)               | Does each snapshot or threshold change take effect exactly two blocks later?                 | `NoBriefFallback`, `NoLaterStakePin`, `NoDeferredFallback` | [`rotation`](alignment/rotation.py)                              |
| [SeatTurnover](SeatTurnover.cfg)             | Does the full store see a replacement registered before, in or after block 256?              | `NoBoundaryRegistration`, `NoExitingSigner`                | [`devnet --turnover`](alignment/devnet.py)                       |
| [SeatRefresh](SeatRefresh.cfg)               | When does the next full store bring all three schedules to the same committee?               | `NoLastFallback`, `NoDeferredSeat`                         | [`devnet --turnover`](alignment/devnet.py)                       |
| [MissEligibility](MissEligibility.cfg)       | Which seated keys owe votes before the first candidate committee takes over?                 | `NoSharedCharge`, `NoFirstCandidateMiss`                   | [`devnet --eligibility`](alignment/devnet.py)                    |
| [MissRelease](MissRelease.cfg)               | Does the thirtieth miss release the seat before or after the full store?                     | `NoReleaseAtStore`, `NoReducedPower`                       | [`devnet --penalty`](alignment/devnet.py)                        |
| [MissReturn](MissReturn.cfg)                 | When does a newly seated bond regain voting power at its new weight?                         | `NoRetainedWeight`, `NoRestoredQuorum`                     | [`devnet --penalty`](alignment/devnet.py)                        |
| [MissRetry](MissRetry.cfg)                   | What happens if the penalty transfer reverts after the store was written?                    | `NoRolledBackFee`, `NoTemporaryFallback`                   | [`retry`](alignment/retry.py)                                    |
| [FinalizeHandover](FinalizeHandover.cfg)     | Can B progress while A waits in FinalizeBlock and the signing set changes?                   | `NoThirdWait`, `NoMinorityProgress`                        | [`wait_vote`](alignment/wait_vote.py)                            |
| [ConsensusLifecycle](ConsensusLifecycle.cfg) | Can A wait in both ABCI calls and still catch up?                                            | `NoDoubleWaitRecovery`                                     | [`wait_vote`](alignment/wait_vote.py)                            |
| [Anchor](Anchor.cfg)                         | What happens if A rejects X because its own L1 cannot confirm the anchor, yet X is decided?  | `NoLagWait`, `NoL1Recovery`, `NoContradiction`             | [`client`](alignment/client.py)                                  |
| [Checkpoint](Checkpoint.cfg)                 | What changes when a pending checkpoint reveals a hash mismatch?                              | `NoPending`, `NoWrongPin`, `NoRecordRetry`, `NoRejoin`     | [`client`](alignment/client.py)                                  |
| [Backpressure](Backpressure.cfg)             | When can a vote at 43 or 44 use a newly landed checkpoint?                                   | `NoFinalOnly`, `NoTwoLandings`                             | [`client`](alignment/client.py), [`supply`](alignment/supply.py) |
| [SignerRestart](SignerRestart.cfg)           | When can A resume at 44 after a restart?                                                     | `NoUnsentWait`, `NoReplayCommit`, `NoRebuiltWait`          | [`restart`](alignment/restart.py)                                |
| [StoreRestore](StoreRestore.cfg)             | What if the app starts two heights behind the last signature?                                | `NoOlderApp`, `NoHomeReplay`, `NoRestoredWait`             | [`restart`](alignment/restart.py)                                |
| [Admission](Admission.cfg)                   | What can change between a positive observer poll and startup with FilePV?                    | `NoExecWait`, `NoPendingInstall`                           | [`restart`](alignment/restart.py)                                |
| [FirstVote](FirstVote.cfg)                   | What does CometBFT prevote while a newer checkpoint is still pending?                        | `NoPendingPrevote`, `NoLimitNil`                           | [`restart`](alignment/restart.py)                                |
| [GenerationExit](GenerationExit.cfg)         | Which vote survives when the worker discovers a new generation?                              | `NoExitAfterPrevote`, `NoExitAfterPrecommit`               | [`restart`](alignment/restart.py)                                |
| [CheckpointExit](CheckpointExit.cfg)         | Can the same app store reopen after a committed CometBFT hash mismatch?                      | `NoReopenAfterAccept`, `NoReopenAfterPrecommit`            | [`restart`](alignment/restart.py)                                |
| [ShutdownRace](ShutdownRace.cfg)             | What can FilePV persist after ABCI disconnects but before Go exits?                          | `NoClosingPrevote`, `NoBothClosingVotes`                   | [`restart`](alignment/restart.py)                                |
| [ProposalRefresh](ProposalRefresh.cfg)       | Can an earlier proposal receive a block prevote after L1 recovery?                           | `NoLateJudgment`, `NoBlockVoteExit`                        | [`restart`](alignment/restart.py)                                |
| [CommitRefresh](CommitRefresh.cfg)           | How far can that block get before the next poll, and which L1 call wins?                     | `NoLateCommit`, `NoStaleSubmission`                        | [`restart`](alignment/restart.py)                                |
| [CommitReplay](CommitReplay.cfg)             | Can a restarted node replay 45 before it observes recovery?                                  | `NoPollDuringReplay`, `NoEarlyKey`                         | [`restart`](alignment/restart.py)                                |
| [CommitStorage](CommitStorage.cfg)           | What survives a failed Commit write and a restart before retry?                              | `NoDirectRetry`, `NoLostPending`, `NoReplayWrite`          | [`storage`](alignment/storage.py)                                |
| [ExecutionRetry](ExecutionRetry.cfg)         | When can FinalizeBlock return after a transient EL reply?                                    | `NoOtherHeadRetry`, `NoCanonicalCompletion`                | [`execution`](alignment/execution.py)                            |
| [ParentRecovery](ParentRecovery.cfg)         | Which height can Info report after the EL loses a committed parent?                          | `NoPrunedInfo`, `NoAlignmentConflict`                      | [`execution`](alignment/execution.py)                            |
| [ParentReplay](ParentReplay.cfg)             | Can the handshake recover 45 when the app and EL disagree on the committed tip?              | `NoPrefixCommit`, `NoReplayPrune`                          | [`execution`](alignment/execution.py)                            |
| [ReplayRestart](ReplayRestart.cfg)           | Which blocks does the app execute after an interruption during replay?                       | `NoUseSaved`, `NoRedoAfterPersist`                         | [`execution`](alignment/execution.py)                            |
| [WalReplay](WalReplay.cfg)                   | What does a validator prevote on restart if its signing file survives but its lock is lost?  | `NoKeptLock`, `NoBelowThird`, `NoUnlock`                   | [`restart`](alignment/restart.py)                                |
| [RecoveryGeneration](RecoveryGeneration.cfg) | How does a generation change at the same height affect the key?                              | `NoQuietRecovery`, `NoStartMatch`, `NoBothDomains`         | [`generation`](alignment/generation.py) (from startup)           |
| [Settlement](Settlement.cfg)                 | Can the original proof and blobs still land after another submitter advances the checkpoint? | `NoFirstCut`, `NoSecondCut`, `NoSuffixBlobs`               | [`check`](alignment/check.py)                                    |
| [RecoveryRace](RecoveryRace.cfg)             | What changes when recovery executes before a pending landing?                                | `NoLandFirst`, `NoRecoverFirst`, `NoNewLanding`            | [`check`](alignment/check.py)                                    |
| [StateSync](StateSync.cfg)                   | Can a node join a halted chain or recover from an interrupted bootstrap?                     | `NoHaltedTip`, `NoBlockReplay`, `NoMovingTarget`           | [`sync`](alignment/sync.py)                                      |
| [FullNodeResume](FullNodeResume.cfg)         | How does a non-voting full node regain trust when the checkpoint advances?                   | `NoResumeLag`, `NoResumeRefresh`, `NoResumeLatest`         | [`resume_chain`](alignment/resume_chain.py)                      |
| [HaltedJoin](HaltedJoin.cfg)                 | Can a full node join and recheck a fixed tip without a successor?                            | `NoTipUnmatched`, `NoTipRechecked`                         | [`sync`](alignment/sync.py)                                      |
| [JoinRefresh](JoinRefresh.cfg)               | How does a full node follow a newer landing while replaying an ancestor?                     | `NoParentReady`, `NoNewTargetWait`, `NoPausedMatch`        | [`sync`](alignment/sync.py)                                      |
| [ProposerRestore](ProposerRestore.cfg)       | What can A sign when its local proposer differs from the replay proposer?                    | `NoTrustedNil`, `NoMinorityNil`, `NoNilWait`               | [`proposer.py`](alignment/proposer.py) (one round)               |

To read a trace, start at its last state and work back to the first
step that made the target true. In a transition, `x` is the old value,
`x'` the new value and `UNCHANGED x` requires both to be equal.
`P ~> Q` requires every occurrence of `P` to be followed by `Q`, possibly
in the same state. One successful trace shows a path exists. The normal
run checks whether every path allowed by `Spec` satisfies that obligation.

### Check the implementation revision

The alignment runners use the [same commit](alignment/check.py) for
the contracts, Rust app, Go launcher and geth module. The [binary switch](#does-changing-the-client-binary-release-a-scheduled-pause)
also stages an earlier CLI. Before advancing the model, compare that
pin with the intended client revision. For example, from
this directory with the upstream repository configured as `origin`,

```sh
git fetch --no-tags origin main
python3 alignment/drift.py FETCH_HEAD
```

[drift.py](alignment/drift.py) reads local Git objects only. Exit 0 means
the target contains the pin and the tracked inputs have the same content.
Exit 1 lists changed paths in the Rust client tree (including the launcher),
Etna protocol docs, contracts, tests, Foundry settings and version,
protocol package manifest, Etna vectors or the root `go.mod` and `go.sum`
used for peer import. Exit 2 indicates a missing, older, divergent or
unreadable revision. This manual check excludes uncommitted changes and
installed dependencies. It cannot establish behavioral equivalence.
See [the revision table](COVERAGE.md#which-revisions-do-these-results-cover)
for a comparison across two different Reth builds.

The Lean examples below link to their own revisions. They provide
context for the assumptions and are outside the alignment runs.

For a changed input, inspect the diff and rerun the affected comparisons
with `--revision <commit>` before updating the shared pin. Check both
directions. A trace generated by TLC must match the implementation's
observations. TLC must also admit the histories recorded by a separate
implementation run. Many runners enumerate the same input grid twice,
including the catch-up, limit and signed comparisons. Anchor, Checkpoint
and Backpressure in `client.py` use a smaller set in the reverse pass. Altered histories
test the trace matcher. They add no implementation schedules. A change
outside these traces needs separate coverage or an explicit limit.

The pin includes the guest header rules in
[#22584](https://github.com/taikoxyz/taiko-mono/pull/22584) and Hoodi devnet
configuration in [#22585](https://github.com/taikoxyz/taiko-mono/pull/22585).
The transition fixtures use local chain parameters. The [host test](#what-happens-when-the-worker-refuses-even-one-block)
exercises native preparation on ordinary blocks. Coverage excludes a
live Hoodi deployment and independent checks of the guest's version and
evidence rules.

[#22586](https://github.com/taikoxyz/taiko-mono/pull/22586) updates the
operator guidance when a generation is superseded. The model tracks the
halt and the subsequent restart decision. The client tests check the
message and distinguish a block's unconfirmed anchor from the node's
own finalized L1 observation.

At [#22576](https://github.com/taikoxyz/taiko-mono/pull/22576),
[SYNC-9-7](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522)
distinguishes refusing an initial state from stopping a running app.
Compare [startup mode 24](alignment/boundaries.rs) with
[checkpoint exit](#checkpoint-mismatch-through-exit-and-restart).
Only a safety halt triggers the app's [fatal evidence write](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/mod.rs#L367-L378).
The client's [Commit storage test](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/tests/finalize.rs#L644-L665)
separately checks that a failed state write leaves no fatal evidence
and that replay succeeds once the path is writable.
[CommitStorage](#commit-write-failure-and-retry) models a failure to create the temporary file.
Other runs assume working storage.

The [#22580 clarifications](https://github.com/taikoxyz/taiko-mono/pull/22580)
distinguish three boundaries. Compare [anchor finality and list availability](#follow-one-decision-through-the-model),
[a failed Commit over ABCI](#launcher-exit-after-a-failed-commit) and
[votes before launcher exit](#votes-between-abci-disconnect-and-launcher-exit).

## Follow one decision through the model

A is initially unlocked. B represents the other voters acting together.
In `NoLagWait`, A has power 1 and B has power 3 at height 42.

1. [Anchor](Anchor.tla) gives A a matching header at L1 height 101.
   Its own L1 has finalized only 100. The matching hash alone is insufficient.
2. [Proposal](Proposal.tla) records A's immediate nil prevote for X in
   `p.first`. B has confirmed the witness. Its votes suffice to decide X.
   Compare the network's `chain` with the blocks applied by A in `f.blocks`.
3. [Finalization](Finalization.tla) checks the **decided** block. A stays at
   41 with `f.gate = "waiting"`. B receives the commit, signs 43 alone and
   needs A again at 44.
4. Follow `NoL1Recovery` for a matching finalized hash at 101 when A's
   finalized head reaches 102. A applies X and 43 in sequence and can vote
   at 44. In `NoBothWaits` it also waits for its EL before applying X.
   In `NoContradiction` the finalized hash at 101 differs. A halts at 41.

The model waits when the only evidence is a lagging, unreachable or
timed-out L1. The client also checks an
[anchor timestamp against the local finalized header](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L496-L521).
Even when L1 lags, a timestamp below the earliest possible value is
[grounds for a halt after retries](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/tests/finalize.rs#L526-L548).
The shared model takes contradictory evidence as an input. A separate
[component trace](#why-can-an-anchor-above-the-finalized-head-still-cause-a-halt)
checks the timestamp threshold and the client's retry window.

[RECOV-8-5](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L466)
separates two cases. ProcessProposal rejects an anchor that the local L1
has yet to finalize. Once L1 shows finality, a missing fallback list
proved by that anchor makes ProcessProposal wait and retry. FinalizeBlock
also waits when it needs that list. The Anchor model assumes the list
is available. The pinned client's [proposal test](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/tests/signers.rs#L422-L468)
and [cold finalization test](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/tests/signers.rs#L274-L326)
cover that second case. [FallbackKeys](#when-the-new-key-list-is-missing)
follows both paths through Commit.

If B misses X's deadline, it prevotes nil. Round 1 can propose Y using
the same witness. A consults its view again and can prevote Y or nil
(`NoFreshVote`, `NoRepeatNil`). When B has exactly two thirds and voted X,
A's nil prevents an X quorum. The next proposal can inherit the parent's
trusted anchor and both voters can support Y (`NoThirdReject`).

### Why can an anchor above the finalized head still cause a halt?

[AnchorTimeTrace](alignment/AnchorTimeTrace.tla) follows one call of
[confirm_anchor](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L431-L462).
It uses the shared anchor verdict for hash agreement and adds the
timestamp comparison and timer inside this call. Run it with the
[ABCI prerequisites](#compare-anchor-checkpoint-and-backpressure-decisions-with-the-rust-app).

```sh
python3 alignment/anchor_time.py "$TLA2TOOLS_JAR" --traces
```

The client checks an anchor at L1 height 67. Its local backend gives
it finalized header 66. If the anchor timestamp is less than the local
timestamp plus one second, the two cannot belong to the same chain.
A second missing height raises that minimum difference to two seconds.
The trace expresses `delta` in seconds since block 65. Block 66 is
12 seconds later. The model adds 34 to L1 block numbers.

[The observer](alignment/anchor_time.rs) keeps the same future alive.
It records the actual RPC calls, virtual time and return value at
each read. The retry interval starts at 100 ms and doubles up to 5 s.
For an impossible timestamp or a finalized hash mismatch, the client
requires conflicting readings spanning at least 5 s. A pending reply
resets that window. An integrity error such as a wrong header number
can halt the client immediately.

| Case | What the backend reports                            | Observation                                                    |
| ---- | --------------------------------------------------- | -------------------------------------------------------------- |
| 1    | The timestamp is one second too early on every read | The seventh read at 6.3 s returns a safety halt                |
| 2    | The timestamp equals the minimum                    | The call is still pending at the 12 s test cutoff              |
| 5    | Case 1 with an RPC error at 3.1 s                   | A new window opens at 6.3 s. The next conflict at 11.3 s halts |
| 9    | The conflict changes from timestamp to hash         | The window continues. The halt at 6.3 s names the hash         |

TLC supplies 10 input sequences. Rust repeats these and adds four
sequences starting two heights behind. For reverse replay TLC can take
any of the five reply types at each read. Only the label, timestamp
offset and reply sequence are inputs. The last column is 0 for pending,
1 for confirmation, 2 for a timestamp halt and 3 for a hash halt.

The mocked L1 can sample different backends across reads. This is a
component comparison with a paused Tokio clock. It does not establish
network latency or run the outer halt persistence path.

### When do L1 replies leave a persistent halt?

```sh
python3 alignment/anchor_rpc.py "$TLA2TOOLS_JAR" --traces
```

[AnchorRpcTrace](alignment/AnchorRpcTrace.tla) starts at L2 block 2 with anchor 65. A proposal for block 3 requires anchor 66. The app rejects it with 65
finalized. A cold `FinalizeBlock` for the same proposal then waits on the
[HTTP adapter](alignment/anchor_rpc.rs). The test server records each call
before replying. A finalized head at 67 still requires the hash at 66.

Watch the `disk`, `payload` and `fatal` columns. Successful finalization
executes once while the disk stays at 2. Commit persists 3. A wrong header
number or inconsistent header hash can halt immediately. A persistent
conflict instead waits for the [retry window](alignment/AnchorClock.tla).
`App::new` on the same directory must either load 3 or refuse to open
because of the saved halt. The latter path must leave the payload untouched.

TLC drives nine histories. Rust repeats them and adds six. In case 15 the
fifth conflicting sample falls back from an unsupported raw header method
to JSON. Losing the conflict there would leave too little time to halt on
the seventh sample. This check uses real HTTP and a real clock with a
scripted L1 and a mock EL. It provides no network latency bound.

## Checkpoint checks and the height limit

**[Checkpoint](Checkpoint.tla)** separates two checks. When X changes the anchor at 42,
its witness must prove a checkpoint at or below parent 41 with the local
EL hash at that height. Independently, A follows the latest checkpoint
in its own finalized L1 view, even when proposals keep the old anchor.
When Inbox slots 253 and 254 show a newer target, A reports itself
untrusted until it can compare the committed chain with that target.
For an ordinary landing this requires both the EL and CometBFT hashes
from slot 257 at the same finalized L1 block.

[SYNC-9-7](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522)
distinguishes missing data from an integrity failure after startup.
`NoPendingReadMiss` reaches a poll without the record. The flag
`c.waitedForRecord` remembers the first such miss in this session.
Further misses can stutter. In `NoRecordRetry` a later read matches.
A reply for another block revokes trust and stops new signatures
even if both stored hashes agree. Compare `NoWrongPin` with
`NoWrongPinAfterWait`. Neither permits a later match in that session.

The order of the two observations matters.

- In `NoELConflict`, A knows the target before reaching 42.
  [FinalizeBlock](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L65-L80)
  [checks the EL hash](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L358-L373)
  at that height even without slot 257. The model records the stop on
  the combined application step. It makes no claim about a durable
  commit of the conflicting block. The fixture defers the slot 257
  read until A reaches the target. The app can also cache the CometBFT
  hash earlier and compare it in FinalizeBlock. That ordering remains
  outside this fixture.
- In `NoLateTarget`, A first learns of the newer target after committing
  its height. The trust worker reads slot 257 before comparing local
  ancestry. While that comparison is pending A can still send a precommit.
  `NoLateConflict` reaches the subsequent stop on an EL mismatch.

Compare `NoLivePending` and `NoResumePending` in SignerRestart. In the
first, A has the key and can still send its precommit. In the second,
A restarted and needs a fresh match to get the key. Neither node can
report trust. See [SYNC-9-5, 6a and 10](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522-L524)
and the [app's comparison](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L149-L188).

In `NoAlertBeforePoll`, A rejects the proposal and signs a nil prevote
while its last trust check still reports ready. The next poll distinguishes
two cases. In `NoAboveParent` the checkpoint is above the local head.
Trust becomes pending and the validator keeps its key. In
`NoAnchorConflict` the checkpoint contradicts a committed hash.
The app records fatal evidence. Compare the [votes around the poll](#votes-around-a-checkpoint-poll).

In `NoRejoin`, a landing overtakes A while it is applying decided blocks.
By the end of the trace A has verified the target and applied 44, even
though the blocks still use the checkpoint at 40. `NoCometConflict`
keeps the EL hash fixed and changes only the CometBFT hash.

Compare two traces at 44, where only A has power. In
`NoLostTrustBeforeSign`, A prevotes, then a checkpoint mismatch
revokes trust before A can precommit. Height 44 cannot be decided.
In `NoLostTrustAfterSign`, the mismatch arrives after A precommits.
The signed quorum still leads to a decision. These Checkpoint schedules
assume that revocation blocks new signatures and preserves existing votes.
[ShutdownRace](#votes-between-abci-disconnect-and-launcher-exit) tests the
first assumption against two separate processes.

**Backpressure** uses small limits `U = 1` and `U = 2`. At the vote for
height `h`, the candidate's selected anchor must prove a checkpoint
`c` with `h ≤ c + U`. With `c = 41`, the last allowed height is 42 or
43 respectively. A landing can be included on L1, then finalized,
while the old anchor still gives exactly the same limit. To vote for
a block beyond that limit, the voters need a proposal adopting a new
finalized anchor that proves a sufficiently advanced checkpoint.

Read `c.included`, `c.final`, `c.candidate` and `c.cuts` in order.
The last sequence retains the checkpoint each decided block actually used.
With `U = 1` and checkpoint 40, `NoStaleReject` shows X rejected at 42,
followed by Y using checkpoint 41. `NoTwoLandings` follows checkpoints
42 and 43 to reach 44. The small limits are fixed per execution.

### Compare anchor, checkpoint and backpressure decisions with the Rust app

Run [client.py](alignment/client.py) here with Python 3.10+, the same TLC
jar and the [pinned client's](https://github.com/taikoxyz/taiko-mono/commit/7de6b358ee250178aa9e867efa6304ca6768b9a6)
Rust toolchain and dependencies available locally. The runner extracts
the selected Git revision to a temporary directory, adds a test module
there and runs `cargo test --locked --offline`. Use `--revision <commit>`
to check a compatible revision. An optional absolute `CARGO_TARGET_DIR`
lets subsequent runs reuse compiled dependencies. The sync runner uses
the `etna-sync` subdirectory of this cache because it adds different
test modules to the same Rust crate. Without either target directory
environment variable (`CARGO_TARGET_DIR` or `CARGO_BUILD_TARGET_DIR`),
the sync runner keeps its build in its temporary tree. Run the Rust
comparisons sequentially or use a separate target directory for each
concurrent run, even at the same revision. If a second tree builds
first, Cargo may reuse its binary for files staged earlier. The ABCI
unit test runner checks the compiled crate directory against its own
temporary tree before accepting observations. Keep the target directory
exclusive for the whole run. The restart test launches its own test
binary again, and a concurrent build can replace it before the child
starts.

```sh
python3 alignment/client.py "$TLA2TOOLS_JAR" --traces
```

[ClientTrace](alignment/ClientTrace.tla) observes the shared `Init` and
`Next` for proposal outcomes at 42, selected decisions and trust polls.
[PressureTrace](alignment/PressureTrace.tla) observes the same transitions
through 44 with separate L1 inclusion and finalization steps.
TLC sends only the input mode and action sequence. The
[Rust test](alignment/client.rs) also runs its own schedules without
those inputs. TLC must reproduce each complete observed sequence and
reject the altered and truncated controls.

| Scenario         | TLC histories | Observations | Independent Rust histories | Negative controls |
| ---------------- | ------------: | -----------: | -------------------------: | ----------------: |
| Anchor           |            15 |           30 |                          5 |                 5 |
| Checkpoint       |            17 |           62 |                         11 |                16 |
| Backpressure     |            11 |           69 |                          5 |                11 |
| FallbackKeys     |             9 |           82 |                          9 |                60 |
| FallbackHandover |             4 |           60 |                          4 |                43 |

Anchor and Checkpoint rows show `mode step status head anchor cut target pin ready`.
The committed L2 head uses L1 block `anchor`, which proves checkpoint
`cut`. The trust worker independently follows checkpoint `target` at
L1 block `pin`. The last bit reports the worker's match only. A safety
halt can leave an earlier match in memory. The harness checks fatal
evidence and compares the stored app state with memory. Add 39 to the
fixture's L2 heights and 35 to its L1 numbers to read model heights.

| Mode | Input                                                                                                    | Steps and expected statuses                                                                                                                                                                                                 |
| ---- | -------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1–3  | L1 behind, unavailable or timed out                                                                      | Step 1 rejects X (2). Steps 2/3 start with finality evidence and 4/5 receive it after a wait. A match commits (3), persistent conflict halts (4). Step 6 accepts and commits Y on the inherited anchor (1).                 |
| 4–6  | X proves the parent, a higher checkpoint or a conflicting parent hash                                    | Step 7 accepts (1), refuses above the parent (5) or refuses a hash conflict (6). Only the last trust comparison halts.                                                                                                      |
| 7–10 | New landing matches, conflicts with local EL, has inconsistent EL words or conflicts with local CometBFT | Step 7 accepts X (1). Step 8 observes a new target without its record (7). Step 9 commits (3) or halts before commit (8). Step 10 retries the record and matches (9) or halts on the record (10), EL (11) or CometBFT (12). |
| 25   | The L1 adapter reports the wrong block for the pinned read                                               | Same setup as 7. Step 10 halts with status 13.                                                                                                                                                                              |

In modes 7 and 25 the Rust fixture can repeat the missing record read
at step 11 after Commit. Both stay untrusted until step 10. Mode 7
matches. Mode 25 returns a typed `HeaderNumberMismatch` on the read of
L1 block 68 (model pin 103). The app records fatal evidence and halts
without requesting another proof. The comparison checks the calls and the file.
The model groups this case with other [failures to validate the pinned header](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L330-L343).

Start with **mode 8**. In order `7 8 9`, the EL mismatch stops
`FinalizeBlock` before it can commit 42. The model includes the failed
application attempt in `Applied`. The projection keeps the prior committed
head at 41. In order `7 9 8 10`, 42 has already committed when the target
arrives. The mismatch surfaces on the record retry and the head stays
at 42. In both cases the proposal itself passed.

The [anchor test](alignment/anchor.rs) keeps one `FinalizeBlock` call
open across the wait and uses paused Tokio time for the retry window.
For step 6, A's L1 stays inconclusive throughout. Both proposal and
finalization of Y proceed without another L1 read.
In modes 4–6, the observation groups the proposal and a separate trust
poll. The matching poll runs before the proposal, the other polls after
the refusal. [ProcessProposal](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L22-L66)
reports the refusal. The [trust worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L188)
records a fatal contradiction. These checks use the app's mock L1,
execution engine and test store, with proof-backed Inbox reads. They
exclude actual signing, CometBFT ordering, live RPCs, crash durability,
EL delays and early caching of the full record. Each scenario runs
separately. Their coverage does not imply all joint interleavings.

#### What releases the height limit after a proof retry?

Run the same offline Rust setup as above, then run

```sh
python3 alignment/supply.py "$TLA2TOOLS_JAR" --traces
```

Follow **mode 4**. The ABCI app commits blocks 1 through 3. Block 3
proves checkpoint 1 at L1 block 66 and reaches the fixture limit
`U = 2`. The [lander](alignment/produce.rs) reads the same envelopes
and fixture Comet hashes. It builds a batch over (1, 3] with reference
block 66. The tip, parent and interior cut all come from this prefix.
The [ABCI observer](alignment/supply.rs) repeats the prefix, checks its
identity and applies the Inbox snapshots reported by the lander.
It compares the EL header and the Comet ID from each request with the
committed values. At 69 it reads back the landing records for 0, 1 and 3
under the same state root and checks the links from 3 to 1 to 0.

| Event                                      | New block reads | Proof calls | Sends | Included / final checkpoint | What the app can prepare        |
| ------------------------------------------ | --------------: | ----------: | ----: | --------------------------- | ------------------------------- |
| Prover busy                                |               2 |           1 |     0 | 1 / 1                       | Placeholder                     |
| Proof available, transaction reverts at 68 |               0 |           1 |     1 | 1 / 1                       | Placeholder                     |
| Same proof, successful receipt at 69       |               0 |           0 |     1 | 3 / 1                       | Placeholder                     |
| L1 finalizes 69                            |               0 |           0 |     0 | 3 / 3                       | Block 4 with a new anchor       |
| Commit 4                                   |               0 |           0 |     0 | 3 / 3                       | Block 5 on the inherited anchor |

At inclusion, `ProcessProposal` rejects a peer proposal carrying the new
witness. After finality it accepts that proposal. The inherited anchor
still fails for 4. Only Commit at 4 changes the stored anchor.
Modes 5 and 7 instead include a cancellation, which causes a fresh read
of both blocks. Modes 8 and 9 stop after two busy polls or a single
reverted transaction. They retain a job and stay at 3.

[SupplyTrace](alignment/SupplyTrace.tla) shares the [client steps](alignment/PressureSteps.tla)
with PressureTrace and the [job outcomes](alignment/LanderStep.tla) with
PublicationTrace. A failed poll preserves the protocol state. Only the
successful poll takes the ordinary inclusion transition. The
[runner](alignment/supply.py) sends the mode and provider or sender
replies to Rust. The reverse pass uses a separately written copy of
the same nine schedules. Both passes compare 50 observations.

Each row starts with `mode step`. Step 11 records the limit, 12 a poll,
13 finality and 14 a commit. The next nine fields
`reply reads proofs sends held result receipt latest checkpoint`
describe the lander poll or are zero on other steps. The last eight
fields `status head anchor cut included finalized proposed peer` use
the pressure projection. It maps L2 1–5 to 40–44 and the adopted L1
blocks 66 and 69 to 101 and 103. The poll fields keep the fixture
heights. A zero peer result means no fresh witness was offered.

The tests use the real ABCI handlers, batch builder and `Runner::step`
with synthetic Comet identifiers and controlled EL, L1, proof and sender
responses. Separate Rust processes exchange [serialized observations](alignment/exchange.rs).
They do not run a live proving service, submit transactions to an Inbox,
or measure throughput or the time to recover. The two blocked prefixes
make no assumption about eventual proof availability.

#### What happens when the worker refuses even one block?

Use the [local devnet prerequisites](#repeat-the-checkpoint-sequence-on-a-local-devnet)
with the lander's `LANDER_ANVIL_IMAGE`. Set `RAIKO2_REPO` to a local
clone containing [the host revision](https://github.com/taikoxyz/raiko2/commit/80c329cb947d78de99550c5c784c0299e05124cf).
Cache the locked Cargo dependencies for both projects first. For repeated
runs, `ETNA_SERVICE_TARGET` can point to a separate host build cache.

```sh
python3 alignment/proof_service.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

[The driver](alignment/proof_service.py) builds the Etna host offline
from the Git object. The client's revision flag applies to taiko-mono
only. The [host lockfile](https://github.com/taikoxyz/raiko2/blob/80c329cb947d78de99550c5c784c0299e05124cf/Cargo.lock)
uses `etna-core` from `af50798bf4`. Keep both lockfiles intact. This
checks interoperability for the chosen histories. The disposable
Anvil fixture uses chain ID 32382 to match the host's built-in L1
profile. No deployed chain is involved.

[ProofServiceTrace](alignment/ProofServiceTrace.tla) maps the pressure
window at 40–44 to local heights 0–4. Four validators reach the limit
at 2. For each [lander request](alignment/proof_service.rs), the live
host reads the local RPCs, runs native preparation and sends an ETN9
packet to a [controlled worker](alignment/service_worker.rs). Hold
that request open while reading the latest and finalized Inbox cuts,
the applied head, the adopted checkpoint and the pressure halt.

| Event | Observation                                                                                                       |
| ----- | ----------------------------------------------------------------------------------------------------------------- |
| 1, 2  | The chain stops at the limit, then a worker request arrives.                                                      |
| 3     | A temporary error keeps the job. Advance L1 before the retry and compare the entire prepared batch.               |
| 4     | A resource limit returns `Rebuild`. At the same checkpoint the next request has half the width.                   |
| 5     | After a single-block refusal, `Runner::run` exits with a non-retryable `Capacity` error and sends no new request. |
| 6     | A competing account lands (0, 2] in the fixture Inbox. The observation still sees finalized height 0.             |
| 7, 8  | Once L1 finalizes, the successor confirms block 3 with checkpoint 2. The validators reach the limit again at 4.   |
| 9     | Only after event 5, the harness creates a fresh Runner for the new checkpoint.                                    |

The worker returns HTTP 413 in both cases. Its JSON error code distinguishes
`INVALID_REQUEST` from `RESOURCE_LIMIT`. The early rival arrives after the
two-block refusal and before the smaller job. That runner stays alive.
Its next step reads the latest L1 snapshot and clears the old size limit
when the checkpoint changes. Anchor adoption permits more L2 blocks.
Both schedules end with a two-block request for (2, 4] and its refusal.

The inputs select a temporary failure first and an early rival, in that
order. TLC supplies 00 and 11. Rust supplies 01 and 10. The rival uses
a mock proof verifier. This exercises the host and error handling without
a successful SGX or ZK proof. It gives no throughput bound or guarantee
of automatic restart.

#### Who publishes a successful worker result?

Run the [native worker comparison](alignment/proof_success.py) with the
same local prerequisites and a clone containing
[Raiko2 80c329cb94](https://github.com/taikoxyz/raiko2/commit/80c329cb947d78de99550c5c784c0299e05124cf).
The [lockfile](https://github.com/taikoxyz/raiko2/blob/80c329cb947d78de99550c5c784c0299e05124cf/Cargo.lock)
pins taiko-mono at `af50798bf4`. The client's `--revision` selects the
client, test harness and contracts. Keep the worker's own lockfile intact.
Use the two revision options together to reproduce the
[other version pairs](COVERAGE.md#native-worker-restarts). They also work with
the refusal and overlapping publication comparisons.
On clients that accept a TLS configuration, the temporary test
initializer sets `tls: None` for the loopback HTTP connection.

```sh
python3 alignment/proof_success.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

[ProofSuccessTrace](alignment/ProofSuccessTrace.tla) uses the same local
limit of two. One [Runner](alignment/proof_success.rs) requests (0, 2]
and then (2, 4]. The first two bits select the winning account for
each range. A 1 means the rival wins. The third input selects the
worker schedule. TLC supplies only these three inputs. Rust independently
chooses the other eight combinations for reverse replay.

| Mode | TLC winners | Rust winners | Worker schedule                                             |
| ---: | ----------- | ------------ | ----------------------------------------------------------- |
|    0 | 00, 11      | 01, 10       | Return both replies normally.                               |
|    1 | 01, 10      | 00, 11       | Refuse the first job, then raise the block budget.          |
|    2 | 00, 11      | 01, 10       | Lose the second reply and restart within the host deadline. |
|    3 | 01, 10      | 00, 11       | Let the host task expire before restarting the worker.      |

With `mode = 1`, event 7 follows event 1. The [stock worker](https://github.com/taikoxyz/raiko2/blob/80c329cb947d78de99550c5c784c0299e05124cf/crates/sgx-runtime/src/etna.rs#L25-L29)
refuses this two-block range with `INVALID_REQUEST`. The
[provider](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/raiko2.rs#L145-L152)
reports a retryable failed task. The [runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L173)
retains the job. The operator fixture advances L1 without moving the
Inbox checkpoint, then restarts only the worker service with the same
endpoint, identity and a budget of two. At the next successful response
`same = 1` requires equality of the complete prepared batch, including
the original L1 snapshot. This differs from the [resource limit](#what-happens-when-the-worker-refuses-even-one-block)
path where the runner reduces the range.

1. At event 1 all four nodes have stopped at height 2. At event 2 the
   stock Raiko2 host and native worker have returned a composed proof.
   The fixture holds the reply at the provider boundary. It checks the
   component type, registered signer and a read-only call to `AnyVerifier`
   for this batch's statement.
2. With a competing send, event 3 records the resulting Inbox checkpoint.
   At event 4 the runner returns `Rebuild` (2) without sending. Otherwise
   it sends once and returns `Settled` (1). For either account check the
   [mined transaction](alignment/included.rs), including the sender, proof
   bytes, ordered blob hashes and successful receipt.
3. Compare `included` with `finalized` and `checkpoint`. A newer included
   checkpoint already makes the old job stale. Progress at event 5 still
   needs finality and adoption at block 3. Event 6 reaches the bound at 4.
   Repeat events 2–4 with a distinct statement. Stop at inclusion of the
   second job, before it becomes final.

**Follow the second job in modes 2 and 3.** After event 6 the
[loopback relay](alignment/service_worker.rs) receives an ETN9 request.
It waits for a successful native result. The fixture checks that result
against the batch statement with a read-only call to `AnyVerifier`,
stops the worker and drops the reply before the host receives it.
The host treats this as a [transport error](https://github.com/taikoxyz/raiko2/blob/80c329cb947d78de99550c5c784c0299e05124cf/crates/prover/src/gaiko2/mod.rs#L315-L357)
and [reuses the encoded request](https://github.com/taikoxyz/raiko2/blob/80c329cb947d78de99550c5c784c0299e05124cf/crates/prover/src/gaiko2/etna.rs#L125-L162).
Mine an L1 block while the Inbox stays at 2. The next attempt finds
the worker port closed. The fixture compares all three POST bodies
within the host task byte for byte and rejects overlapping requests.

| Event | Observable transition                                                                               | Lander provider calls (`calls`) | Proofs at the gate (`verified`) |
| ----: | --------------------------------------------------------------------------------------------------- | ------------------------------: | ------------------------------: |
|     8 | The completed second reply is lost.                                                                 |                               2 |                               1 |
|     9 | The host retries while the worker is offline.                                                       |                               2 |                               1 |
|    11 | Only in mode 3, the relay holds the next POST until the host returns a temporary error (outcome 3). |                               2 |                               1 |
|    10 | The worker is back. A request for the original batch is waiting.                                    |                          2 or 3 |                               1 |
|     2 | The fixture verifies the second provider reply and holds it at the gate.                            |                          2 or 3 |                               2 |

In mode 2, event 10 is a retry inside the original host task. In mode 3
the fixture sets the host deadline to 45 seconds and the runner timeout
to 90 seconds. After event 11 it restarts the service, then calls
`Runner.step` again. The provider call count rises to 3. The new task
may encode the job again. `same = 1` compares the complete prepared
batch, including its earlier L1 pin, at events 9, 11, 10 and 2. At each
observation before publication, the four apps still report height 4
and checkpoint 2. The limit prevents block 5.

`SuccessProgress` checks that a lost reply leads to the second
publication in the scheduled recoveries, assuming weak fairness of
`SuccessNext`. It does not bound real time or guarantee operator
intervention. [Separate controls](COVERAGE.md#would-the-properties-catch-a-changed-rule)
disable each recovery path while keeping fairness.

This uses a disposable devnet and the stock service in `native` mode.
The fixture owner registers a fresh bootstrap identity with
`InsecureSgxVerifier` before requesting a proof. The Inbox exercises
the composed verifier on each successful publication. This supplies no
evidence of hardware attestation, ZK proving or production throughput.
The competing send uses the same returned proof.

#### What if the lander times out first?

Run this [comparison](alignment/host_restart.py) with the
[native worker setup](#who-publishes-a-successful-worker-result).
Use [both version options](COVERAGE.md#native-worker-restarts) for the newer client.

```sh
python3 alignment/host_restart.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

The [fixture](alignment/host_restart.rs) holds a successful development
worker reply for (0, 2] before it reaches the host. It checks that reply
against the original batch and verifier. The [lander's 12-second timer](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L226-L235)
expires while the host still has a 45-second worker timeout. The
[runner retains the job](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L174).
Both deadlines are fixture settings.

With `cold = 0`, keep the original host. With `cold = 1`, stop it,
discard its pending reply and start a new process at the same URL
with the same configuration and an empty memory store. Leave the
lander and worker running. Advance L1 by one block, sample the host
queue, then release the reply if the original host is still up. With
`covered = 1`, a rival publishes the original proof before the lander's
[next checkpoint check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L295-L334).

| Input source | cold | covered | Provider calls | Worker POSTs | Local outcome |
| ------------ | ---: | ------: | -------------: | -----------: | ------------- |
| TLC          |    0 |       0 |              2 |            1 | Settled       |
| Rust         |    1 |       0 |              2 |            2 | Settled       |
| Rust         |    0 |       1 |              1 |            1 | Rebuild       |
| TLC          |    1 |       1 |              1 |            1 | Rebuild       |

Read [the trace](alignment/HostRestartTrace.tla) from left to right.
After the two inputs and the event, `calls`, `posts`, `replies`, `sent`
and `rival` count calls to the provider, worker POSTs, replies to the
lander and sends by each account. The local outcome is 3 for the
deadline, 1 for Settled, 2 for Rebuild and 0 elsewhere. At events 6
and 7, `same = 1` requires two equal prepared batches, including the L1
pin. Columns 11–15 give the included and finalized tips, the local head,
its committed checkpoint and whether the next height is blocked.

The final column counts running tasks from the isolated host's
[SGX queue](https://github.com/taikoxyz/raiko2/blob/e51744fafeca4759d9969d6d9a82ebe0cc60ee19/bin/raiko2/src/server/handlers/proof_api.rs#L1335-L1394).
It reads 1 at the deadline. Before the next poll it reads 1 on the
original host or 0 after restart, even if a rival will publish.
The counter measures running work. It cannot identify a stored
result or a task incarnation. A successful retry with one worker POST
is the evidence for reuse.

Follow events 1–4 from the first stop through the held reply, deadline
and host decision. Event 5 records the rival receipt. Event 6 occurs
only on a second worker POST. By event 7 exactly one account has landed
the batch, yet the apps still report height 2 with checkpoint 0. Event
8 observes height 4 with checkpoint 2 after finality. The fixture checks
the mined transaction, sender and proof on both publication paths.

`HostProgress` requires every modeled deadline to reach event 8 under
weak fairness of `HostNext`. The model schedules host availability and
L1 progress. This leaves persistent host storage, simultaneous lander
restart and recovery of two pending proof types untested.

#### Which checkpoint survives a competing landing and a restart?

Use the [native worker setup](#who-publishes-a-successful-worker-result).
The fixture stops the fourth validator's app and CometBFT after the
native development worker returns a proof for (0, 2]. Its EL stays up
at 2. Three validators can still reach quorum. Another account publishes either (0, 1] or (0, 2].
The shorter range uses a separate proof.

```sh
python3 alignment/overlap_trust.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

[The comparison](alignment/overlap_trust.py) uses three inputs. `cut`
is the rival tip. `early = 1` restarts the validator before the original
runner continues. `late = 1` lets the runner finish its
[checkpoint recheck](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L254-L277)
before the rival lands, pausing at the entry to the sender. With
`late = 0` the rival lands while the proof reply is held.
With `late = 2`, the local provider has a successful gas estimate.
[The test](alignment/estimate.rs) holds this one reply until the competitor
lands, then delivers it unchanged. TLC drives 110, 200, 101, 211, 102
and 212. Rust chooses 100, 210, 111, 201, 112 and 202.

| Rival tip | Time of competition                                   | Attempts |      Local receipts | Parent stored at 2 | Runner outcome                  |
| --------- | ----------------------------------------------------- | -------: | ------------------: | -----------------: | ------------------------------- |
| 1         | Before recheck or before estimation                   |        1 |           1 success |                  1 | `Settled`                       |
| 1         | After estimation, sufficient limit (controlled quote) |        1 |           1 success |                  1 | `Settled`                       |
| 1         | After estimation, original limit too low              |        2 | 1 revert, 1 success |                  1 | Retryable error, then `Settled` |
| 2         | Before recheck                                        |        0 |                   0 |                  0 | `Rebuild`                       |
| 2         | Before estimation                                     |        1 |                   0 |                  0 | Retryable error, then `Rebuild` |
| 2         | After estimation                                      |        1 |            1 revert |                  0 | `Rebuild`                       |

Read [the trace](alignment/OverlapTrustTrace.tla) alongside
[the Rust fixture](alignment/overlap_trust.rs).

1. Event 1 holds a verified two-block job. Model height 40 is this
   network's generation start at 0. [The origin check](alignment/PressureSteps.tla)
   requires a self-link and an empty Comet hash, as well as agreement
   with the proof parent. [The job check](alignment/proof_service.rs)
   reads the checkpoint and landing at the original L1 block.
   For `late = 2`, event 8 records the successful estimate before the
   validator stops. Check that neither pending nor mined nonce has changed.
2. Event 2 observes the rival's successful receipt. Event 3 is the
   optional early restart. L1 inclusion can change the runner's decision
   while the validators' finalized checkpoint stays at 0.
3. With `cut = 1` and `late = 0`, the [runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L323-L354)
   and the [Inbox](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L457-L481)
   both check the intermediate leaf against the stored EL and Comet
   hashes. With `late = 1` or `2`, the runner still sees checkpoint 0
   at the first recheck. The Inbox sees 1 on the first local submission.
   If that submission reverts, the runner also checks the leaf at 1
   when handling the failure and again on retry. Each
   [mined transaction](alignment/included.rs) carries the original
   proof and ordered blob hashes for both blocks.
   [The new record](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L589-L602)
   names 1 as its parent. The earlier record remains readable.
4. With `cut = 2` and `late = 1`, event 7 samples the
   [estimate error](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L147-L161)
   before another [step on the same runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L174).
   The [RPC observer](alignment/estimate.rs) requires a single matching
   `AlreadySettled()` response to `eth_estimateGas` and no local
   `eth_send*` request. Both pending and latest nonces stay fixed.
   No second proof request follows. Event 4 records the completed decision.
5. With `late = 2`, check the original estimate against the gas limit
   in the local transaction. The rival receipt precedes it by at least
   one L1 block. The local sender consumes one nonce even when its
   [receipt shows a revert](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L278-L292).
   At `cut = 2` the failed transaction returns `AlreadySettled()`.
   The runner sees that the checkpoint covers the entire job and
   returns `Rebuild` on the same step.
6. At `cut = 1` and `late = 2`, TLC permits either first receipt.
   With Anvil's original estimate the runs reached event 9. Check the
   failed receipt and the [call trace](alignment/overlap_trust.rs). An inner call used up
   its gas and the enclosing calls reverted with empty output. Check
   that the runner reports a retryable error, keeps the prepared batch
   and proof bytes, estimates again and uses the next nonce. The local
   runner sends no further proof request.
7. Event 4 after this retry is a distinct observation. In one run the
   rival landed in L1 block 28, the local transaction reverted in 29
   and the retry succeeded in 30. This local chain finalizes two blocks
   behind its tip. The Inbox has checkpoint 2, the finalized checkpoint
   is 1 and the online apps reach 3. A validator that has already
   restarted checks the EL and Comet hashes at 1. A stopped validator
   still has EL head 2.
8. At event 5 the active validators reach 4 with checkpoint 2.
   A validator that stayed down still has EL head 2 and unchanged
   signing state. Event 6 brings it back. Compare its
   [historical L1 view](alignment/join_landing.rs), committed Comet block
   and finalized EL block at height 2. At the earlier restart,
   [trust at the switch](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L168-L185)
   requires no local Comet block at 0.

The output starts with the three inputs and event. `width` counts blocks
in the original job. `included finalized parent` describe the Inbox.
`sends rival` count mined local receipts and rival sender calls.
`head` is the first app's height. `online el trusted` describe the
fourth validator. Ignore `trusted` while offline. `attempts` counts
local sender calls, including a failed estimate. `outcome` is 0 between
decisions, 1 for settlement, 2 for rebuild, 3 for a retryable estimate
error or 4 for a retryable mined revert. `reverted` counts local
receipts with failed execution.

The temporary lander tests use the workspace's locked Tower dependency
and Alloy RPC types. The test extends the sender's network timeout to
180 seconds while controlling the estimate reply. The [transaction manager](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/manager.rs#L793-L815)
still sets the gas limit. In the example above the first limit was
181,117 and the second was 188,734. The successful retry used 186,310.
These are measurements for that job and local configuration. TLC treats
the first receipt as an input to the comparison and does no gas arithmetic.
The model groups catch-up into one step. This comparison mines each
receipt separately. The next one orders the two senders in one block.

#### Can two landings share one L1 block?

Use the [native worker setup](#who-publishes-a-successful-worker-result)
and the [same revision pairs](COVERAGE.md#native-worker-restarts).

```sh
python3 alignment/same_block.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

The [fixture](alignment/same_block.rs) gives the local runner a job
for (0, 2]. The rival uses the same proof or gets a separate proof
for (0, 1]. Both accounts use the stock gas estimator. The test varies
when the local sender requests its estimate and [holds a successful
RPC response](alignment/estimate.rs) until the sender can proceed.
Only the disposable Anvil miner uses FIFO ordering.

| `timing` | Rival tip | First in pool | Local decision                                    | Local nonces spent |
| -------: | --------: | ------------- | ------------------------------------------------- | -----------------: |
|        0 |    1 or 2 | Local         | Settle, then the rival reverts                    |                  1 |
|        1 |         2 | Rival         | Rebuild after the local transaction reverts       |                  1 |
|        1 |         1 | Rival         | Retry after the local transaction runs out of gas |                  2 |
|        2 |         1 | Rival         | Both land in the same block                       |                  1 |
|        2 |         2 | Rival         | Wait after a refused estimate, then rebuild       |                  0 |

For 0 and 1 both estimates see an empty pool. For 2 the rival has
already entered the pool when the local sender requests an estimate.
In [the model](alignment/SameBlockTrace.tla), `EstimateLocal` evaluates
the full batch against the records the rival would leave behind.
[The same rule](Settlement.tla) evaluates the actual transaction later.
A pending estimate cannot change the stored records.

[LAND-6.1-2 through LAND-6.1-8](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L285)
keep the original proof and blobs valid when the checkpoint advances
to a matching interior leaf. The gas limit is a separate question.
A new transaction can use that proof with a fresh estimate and nonce.

`MineFirst` and `MineSecond` share an L1 pin. No observation, app
step or finality update can occur between them. The fixture verifies
the canonical hash, transaction count, receipt indices, nonces and
signed gas limits. A retry uses a later pin. TLC exports seven
histories for six inputs. It leaves gas arithmetic to execution.
The [driver](alignment/same_block.py) supplies only the rival tip
and timing. For timing 1 and a one-block prefix it selects the trace
by the first local receipt. TLC also permits that estimate to suffice.
The table shows the outcomes observed with Anvil's original estimates.

Read the 20 columns in groups.

1. `prefix timing event` identify the run and sample. Events 1–3
   show the empty pool and successive admissions. `pending rival_pending`
   count outstanding nonces. At event 2, a pending prefix already
   gives `simulated = 1`, but the canonical `included` value read at
   the latest block hash is still 0.
2. Timing 2 inserts event 8 after event 2. `quote` retains the first
   local estimate result (0 absent, 1 accepted, 2 already covered).
   For rival tip 2, the [RPC observer](alignment/estimate.rs) checks
   the failed `eth_estimateGas` response ID and exact `AlreadySettled()`
   data. The [sender](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L147-L156)
   reports a retryable error. The observer counts zero local `eth_send*`
   requests. Only the rival is mined and there is no event 3.
   On the next step the [runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L174)
   checks the retained job and returns `Rebuild` without a new proof.
3. Event 4 follows mining. `nonce rival_nonce` include each mined
   revert. `first` identifies the sender at index 0 (1 local, 2 rival).
   `local rival` keep the original receipts (0 absent, 1 success,
   2 already settled, 3 traced gas exhaustion). `blocks` counts
   distinct blocks containing the original submissions.
4. `outcome` records the runner decision (0 between decisions,
   1 settled, 2 rebuild, 3 retryable revert, 4 estimate refused).
   If gas ran out, event 5 waits for the prefix to become final.
   Event 6 checks the next nonce, a fresh estimate, unchanged proof
   and blob hashes, and `included finalized parent = 2 1 1`. The
   prefix record must match the intermediate leaf of the full batch.
5. All four apps must agree on `head checkpoint`. Each Comet node
   and EL must reach that height. The four ELs must agree on the
   head hash and on the hash at height 2 from the original batch.
   The [sampler](alignment/proof_service.rs) requires at least one app
   to report backpressure for `blocked = 1`. Event 7 requires finality at
   2, adoption of that checkpoint and a height of 4.

This comparison fixes miner ordering and the local finality schedule.
It makes no prediction about public mempools or the frequency of a
retry. Under weak fairness, `BlockProgress` checks that a run reaches
the final sample once the senders reach the empty pool.

#### What if the first estimate already covers the prefix?

Keep the same [native worker setup](#who-publishes-a-successful-worker-result)
and [revision pairs](COVERAGE.md#native-worker-restarts). Run this
optional comparison separately.

```sh
python3 alignment/estimate_margin.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

The [local test transport](alignment/estimate.rs) adds `floor(gas / 8)`
to the first successful nonzero estimate. It leaves the rival's estimate
and any retry unchanged. Compare the two values on each `ETNA-QUOTE`
line with the gas limit of the signed local transaction. In one same-block
run Anvil returned 181,105. The sender signed for 203,743 and used 186,298.
The margin selects a branch for testing. TLC does no gas arithmetic.

[The driver](alignment/estimate_margin.py) requires three Rust histories
to match the existing TLC projections. In each, the rival lands (0, 1]
first and the local transaction lands (0, 2] with parent 1 on its first try.

- In `SameBlockTrace` input `1 1`, event 4 shows two successes.
  Event 7 follows without the retry at events 5 and 6.
- In `OverlapTrustTrace` inputs `1 0 2` and `1 1 2`, the local
  transaction lands in a later block. Event 4 shows one send and
  no revert, with or without the early restart. Event 9 is absent.

Both paths end at finalized checkpoint 2. Checking only that checkpoint
would hide the difference in receipts and nonces.

#### What if the pending rival disappears?

Use the [native worker setup](#who-publishes-a-successful-worker-result)
and the [client and host revisions](COVERAGE.md#native-worker-restarts).

```sh
python3 alignment/pending.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces
```

Two accounts hold the same proof for (0, 2]. The second account queues
its transaction while the local lander is about to estimate gas. The
[model](alignment/PendingTrace.tla) uses the pending Inbox view to
estimate and the mined checkpoint to decide whether to keep a job.
The [local fixture](alignment/pending.rs) stops automatic mining, then
mines the rival transaction or removes it by hash after cancelling its
sender. It checks that the transaction carries the original proof,
calldata, ordered blob hashes, gas limit and nonce.

The [driver](alignment/pending.py) sends only `rounds` and `keep`.
Here `rounds` counts local estimates refused while the rival is pending.
A value of 1 for `keep` mines that transaction. TLC drives `1 0` and
`2 1`. Rust selects `1 1` and `2 0` independently. All four schedules
appear in the TLC export.

| Event | Observation                                                                                                            |
| ----: | ---------------------------------------------------------------------------------------------------------------------- |
|     1 | The local runner holds the proof. Neither sender has broadcast.                                                        |
|     2 | The rival is pending. The simulated tip is 2. The mined and final tips are 0.                                          |
|     3 | Each refused estimate returns `AlreadySettled()` with the matching RPC ID. There is no local broadcast or nonce use.   |
|     4 | Mining gives the rival the only receipt. Removal leaves both nonces unchanged and returns the simulated tip to 0.      |
|     5 | Only after removal, a fresh local estimate succeeds. The local sender queues the original job with its original nonce. |
|     6 | The local runner reports `Settled` after its own receipt, or `Rebuild` after a rival receipt.                          |
|     7 | With no new L2 blocks, the next poll returns `Waiting`. Retaining the old job would produce another `Rebuild`.         |
|     8 | Finality and anchor adoption let the apps reach 4 with checkpoint 2.                                                   |

Read `attempts` as calls to the local sender, `covered` as matched
refusals and `sends` as local RPC submissions. `proofs` counts provider
calls. The `nonce` and `rival_nonce` columns measure increases from each
account's mined nonce just before the race. At event 6 exactly one
account has spent a nonce. The other has no receipt. The outcome codes
are 0 for a sample without a step result, 1 for `Settled`, 2 for
`Rebuild`, 3 for `Waiting` and 4 for the retryable refusal.

To check the model against the code, start at event 3.

1. In `TryLocal`, the pending view covers the batch. The
   [transaction sender](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L147-L156)
   classifies the estimate error and
   [the runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L154-L174)
   puts the job back. Compare `attempts`, `sends` and `nonce`.
2. In `Reconcile`, the [mined checkpoint](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L322-L332)
   determines whether a retry is still possible. If the rival left
   the pool, [the stored proof](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L226-L235)
   lets the runner retry without another provider call.
3. `IdlePoll` observes the next call to `step`. The two alternatives
   at event 6 both lead to `Waiting` at event 7. In the reverse direction
   the matcher also rejects a second `Rebuild` at this point, even if
   all the final heights agree.

`PendingProgress` assumes weak fairness and resolution of the pending
transaction after the specified refusals. The test calls `Runner::step`
explicitly. It leaves the duration of a pending transaction, replacement
fees and indefinite retries outside the comparison.

#### Which parent survives two landings in one block?

A lander prepares a proof for `(0, 4]`. Another account lands height 1
while the proof is in flight. In the next L1 block a third account
lands height 3 before the original transaction executes. Look at
[the two events and writes](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L362-L371).
The last transaction still carries the full range. It emits
`Landed(0, 3, 4)` and the stored path back from 4 is **4 → 3 → 1 → 0**.
The finalized checkpoint moves from 1 to 4 in one step. Sampling
that checkpoint alone would miss height 3.

Use the Rust, Go, Forge and [local devnet](#repeat-the-checkpoint-sequence-on-a-local-devnet)
prerequisites and the pinned lander images. Run the [comparison](alignment/three_landers.py)
with `--revision` to select a [tested revision](COVERAGE.md#three-landers-in-two-blocks).

```sh
python3 alignment/three_landers.py "$TLA2TOOLS_JAR" --traces
```

The four inputs are `prefix target parent timing`. The first account
lands `prefix` (1 or 2) alone. The peer prepares through `target` (3
or 4) from `parent` (0 before that landing, or the new prefix after it).
The local runner always starts at 0. Find `[[1,3,0,1,` in the
JSON output for this example. Compare the four histories starting
with `[[1,4,0,` to see how costs change at an identical tip and parent.

| Timing | Order in the second block                 | Local result if the peer targets 3 | Local result if the peer targets 4      |
| -----: | ----------------------------------------- | ---------------------------------- | --------------------------------------- |
|      0 | Local first, both quoted before admission | Settles, peer pays for a revert    | Settles, peer pays for a revert         |
|      1 | Peer first, both quoted before admission  | Settles with parent 3              | Pays for a revert and rebuilds          |
|      2 | Peer pending before local estimate        | Settles with parent 3              | Estimate refused, rebuilds after mining |
|      3 | Peer mined before local proof returns     | Outside the two-block bound        | Rebuilds without an estimate            |

Read [the projection](alignment/ThreeLanderTrace.tla) next to
[the Rust test](alignment/three_landers.rs). After the inputs, each row has
`event block local_pool peer_pool local_nonce peer_nonce quote first
local_receipt peer_receipt outcome included pending finalized records
final_records parent3 parent4 snapshot signals final_signals`.

- Events 1 and 2 bracket the prefix landing. Event 3 has one transaction
  pending. Event 4 shows both pending or the
  [refused estimate](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L147-L156).
  Timing 3 skips event 4. The pool and nonce columns count pending and
  mined transactions per account. Quote codes 0, 1 and 2 mean no
  estimate, an accepted estimate and a refusal.
- At event 5, inspect [the receipt checks](alignment/three_evidence.rs).
  `first` is 1 for local or 2 for the peer, zero before mining.
  Receipt code 0 means no receipt, 1 means a paid `AlreadySettled`
  revert and `1 + c` means success at checkpoint `c`. Here `c` is
  positive because the first block already advanced the checkpoint.
  The fixture checks both balances and fees, transaction positions,
  proof bytes, ordered blob hashes and the exact verifier call.
- Event 6 occurs only when [the runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L174)
  kept the job after a declined estimate. Event 7 is the idle poll.
  Outcomes 0 through 4 mean no poll result, waiting, rebuild, settled
  and retryable estimate refusal. Compare the [checks before sending
  and after a paid revert](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L255-L289).
- Events 8 and 9 advance the finalized tag with two empty L1 blocks.
  `block` counts L1 blocks since the initial sample. Bit `h-1` in each
  record mask denotes a stored landing at `h`. For the example, compare
  `records = 13` at event 5 with `final_records = 0, 1, 13` at events
  5, 8 and 9. The fixture pins both sets of records by canonical L1 hash.
  `parent3` and `parent4` give the latest stored links, zero if absent.
- Compare `snapshot` at events 5, 6 and 7. It records
  [the runner's calls](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/l1.rs#L64-L95)
  since the preceding sample. Zero means no read. Codes 1 and 2 mean
  it read the checkpoint and the corresponding landing at one canonical
  L1 hash before or after obtaining a local receipt. For `[[1,4,0,1,`,
  the runner checks again after the paid revert at event 5 and once more
  at event 7. With `[[1,4,0,2,` the first query after mining comes at event 6.
- `signals` and `final_signals` are separate masks from
  [SignalService](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/shared/signal/EtnaSignalService.sol#L60-L79).
  Compare them with the two Inbox masks. The event carries the EL
  hash and state root. The stored checkpoint returns a zero hash and
  the actual root. Each successful transaction must emit
  `CheckpointSaved` before `Landed`. The test checks every root against
  its L2 header and requires `SS_CHECKPOINT_NOT_FOUND` for gaps.

[Lean's landing rule](https://github.com/taikoxyz/taiko-mono/blob/52c2f99a1fb4e5c8e04542a757976252aa616c8d/packages/formal/etna/EtnaModel/Land.lean#L68-L98)
writes the execution checkpoint as the parent for one successful call.
Here `Execute` applies the shared [settlement rules](Settlement.tla)
at each transaction in order. `SaveSignal` retains each successful
write, even when another write follows in the same block.
`ThreeOrder` checks the observable rows.
`ThreeProgress` assumes weak fairness in this fixed schedule, including
proof return, FIFO mining and a two-block lag to finality. The first
finalized snapshot is an RPC observation. The test does not poll a
validator between the two finalized tips.

The four inputs matter when reading a trace. Removing them leaves
12 distinct observation sequences for 28 schedules. For example, when
the local transaction runs first, a peer targeting 3 and a peer
targeting 4 can both pay for the same revert. Changing the peer's
proof parent alone preserves every projected result. The Rust test
checks the [prepared range](alignment/three_landers.rs) against the
inputs and compares the [mined calldata and blob hashes](alignment/included.rs)
with that batch, including for reverts. The offline rows alone cannot
establish which range was submitted.

Only the disposable Anvil miner uses FIFO. The fixture supplies decisions
and opaque proof bytes. The mock accepts multiple statements, so the
trace must show the actual statement and proof passed to the verifier.
This comparison checks publication and execution order. It gives no
guarantee about proof generation, production fees or public pool order.

#### Does a fee bump broadcast a second transaction?

Follow one [`TxSender::land` call](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L102-L131).
The runner requests one proof for `(0, 4]`. An optional competing
landing advances the checkpoint to 2 during proving. The local sender
submits its transaction and waits for a receipt. The fixture lets the
[resubmission timer](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/manager.rs#L1070-L1122)
fire zero, one or two times while the original is pending. After eviction it
fires once more to submit the new version.

The [transaction manager](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/manager.rs#L1373-L1387)
estimates gas again for a higher fee. Anvil's pending block includes
the sender's original transaction, so the estimate sees height 4 and
returns `AlreadySettled`. The manager keeps waiting on the original.
This differs from [a refusal on the first estimate](#what-if-the-pending-rival-disappears),
which returns control to the runner.

[Taiko #22547](https://github.com/taikoxyz/taiko-mono/issues/22547)
tracks this limitation of the pinned manager. If the client adopts
the fallback proposed in [base/base #7157](https://github.com/base/base/pull/7157),
a replacement that reverts on pending can be estimated on latest.
Revisit the `rounds > 0` schedules in [ResubmitTrace](alignment/ResubmitTrace.tla)
at that upgrade. An earlier fee bump can then be the expected behavior.

Use the [same local prerequisites](#which-parent-survives-two-landings-in-one-block)
and run the [driver](alignment/resubmit.py). Use `--revision` to select
a [tested commit](COVERAGE.md#resubmission-with-one-runner-call).

```sh
python3 alignment/resubmit.py "$TLA2TOOLS_JAR" --traces
```

Compare the histories beginning with `[[2,2,0,` and `[[2,2,1,`.
The inputs are the prefix height (0 or 2), the number of refused
estimates while pending (0, 1 or 2) and the pool schedule. The first
two schedules keep (0) or drop (1) the original on one node.
The table shows two refusals. Compare `[[2,0,1,`
to remove the original before its first fee tick. The next estimate
still succeeds, so the earlier refusals are optional.

|   Event | Original retained                     | Original evicted                               |
| ------: | ------------------------------------- | ---------------------------------------------- |
|       1 | Proof requested at 0                  | Same                                           |
|       2 | Original pending above 2              | Same                                           |
| 3 twice | Three estimates so far, one broadcast | Same                                           |
|       4 | Skipped                               | Pending height returns to 2. No nonce spent    |
|       5 | Skipped                               | Fourth estimate succeeds. New hash, same nonce |
|       6 | Original receipt                      | New receipt. The original has none             |
|       7 | Runner waits at 4                     | Same                                           |
|    8, 9 | Finalized tip moves to 2 and then 4   | Same                                           |

After the three inputs, each row reports
`event estimates covered sends pool nonce receipt paid included pending
finalized records final_records snapshot outcome peer_pool peer_pending
polled`. Estimates, covered
estimates and broadcasts are cumulative. `covered` counts the exact
estimate refusal above. Pool and
receipt codes are 0 for absent, 1 for original and 2 for the new hash.
Nonce is the mined delta. Paid is 1 when the balance debit matches the
receipt's gas and blob fees. The seven fields from `included` through
`outcome` use the
[three-lander conventions](#which-parent-survives-two-landings-in-one-block)
starting with the three checkpoint heights, followed by the two Inbox
masks, the checkpoint query and the runner result. On one node the
last three fields stay zero.

The [Rust fixture](alignment/resubmit.rs) checks the publication bytes,
ordered blob hashes, sender and nonce in the pool. It checks that the
new version retains the previous gas limit as a floor and at least
doubles all three [fee caps](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/blob_fee_policy.rs#L98-L112).
Only one hash can have a receipt. The [model](alignment/ResubmitTrace.tla)
tracks the version and the debit. It assumes fee arithmetic, a two-block
finality lag, the specified pool actions and weak fairness through the
last poll and finalization. The test configures a two-second fee timer
and a 50 ms receipt poll.

#### Which hash wins when two pools disagree?

The original can win even after a higher bid. Take the three rows
beginning with `[2,2,2,10`, `[2,2,3,10` and `[2,2,4,10` in the
[same run](#does-a-fee-bump-broadcast-a-second-transaction). One proof
covers heights 1 through 4. Both nodes start at the same L1 block with
checkpoint 2. The first node has the original. After two refused
estimates the [test transport](alignment/pools.rs) sends the manager's
next estimate to the empty second pool. The estimate succeeds. Both
pending blocks now predict 4, each from a different transaction.

Event 10 comes **between 5 and 6**. The test chooses the mining node
and waits for the manager to request both receipts there. At this
point neither version has a receipt.

| Schedule | Mining node                           | `pool` | `peer_pool` | Receipt at event 6 |
| -------: | ------------------------------------- | -----: | ----------: | ------------------ |
|        2 | First                                 |      1 |           2 | Original           |
|        3 | Second                                |      2 |           1 | Higher bid         |
|        4 | First, after receiving the higher bid |      2 |           2 | Higher bid         |

In schedule 4 the fixture captures the signed bytes when the manager
broadcasts the higher bid to the second node. It submits those bytes
directly to the first node and checks the returned hash. The manager
itself makes two broadcasts. Compare schedules 3 and 4. The winning
version and final checkpoint are identical. The transaction in the
other pool distinguishes the two routes.

`pool` follows the active endpoint. `peer_pool` and `peer_pending`
describe the other node's transaction and simulated checkpoint.
They are zero placeholders at event 1, before the state copy. Sampling
the second node starts at event 2. At event 10, `polled` records
receipt requests on the selected endpoint since the mining node was
chosen. A value of 1 means the original, 2 the higher bid and 3 both
hashes in either order. The manager
[starts a poller for the new hash](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/manager.rs#L1230-L1253)
and [returns the first confirmation](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/manager.rs#L1104-L1142).
The fixture delays mining to observe both requests. The client has no
such barrier.

Two Anvil processes share an isolated test network. The harness copies
the L1 state before the first broadcast and checks the parent hash,
chain ID, nonce and balance. The runner reads checkpoints directly from
the mining node. Only the transaction manager changes endpoints. The
other node stays paused through finalization. The test does not model
block import there, public gossip, fee ceilings or production timing.

#### What does the other pool keep after import?

Before import, a pending transaction reserves the next nonce. After
import, the chain has consumed it. Both views can report the **same
pending nonce** even though the pool is now empty.

Run the [comparison](alignment/peer_pool.py) with the same prerequisites
as [the two-pool test](#does-a-fee-bump-broadcast-a-second-transaction)
and a local Go toolchain with the pinned root module dependencies cached.

```sh
python3 alignment/peer_pool.py "$TLA2TOOLS_JAR" --traces
```

Look for `peer::native` with input `[2,2,1]`. The higher bid is in the
peer's pool. The original wins on the other node. The last eight fields
of the four observations show why looking at the pending nonce alone
would miss the change.

| Event             | Blocks imported | Held | Receipt | Committed nonce | Pending nonce | Paid | Tip | Rejected |
| ----------------- | --------------: | ---: | ------: | --------------: | ------------: | ---: | --: | -------: |
| Before import     |               0 |    2 |       0 |               0 |             1 |    0 |   2 |        0 |
| After import      |               1 |    0 |       1 |               1 |             1 |    1 |   4 |        0 |
| Repeat original   |               1 |    0 |       1 |               1 |             1 |    1 |   4 |        1 |
| Repeat higher bid |               1 |    0 |       1 |               1 |             1 |    1 |   4 |        3 |

Each row starts with `prefix route depth event`. Events 1 to 4 follow
the table. Hide the first three inputs. Only four distinct final
rows remain across the twelve histories. Even keeping events 2 to 4
cannot distinguish more than four. The peer's transaction and tip
before import bring the count back to twelve.

Nonces are deltas from the parent. `held` and `receipt` use
1 for the original, 2 for the higher bid and 0 for neither.
`rejected` accumulates bit 1 for the original and bit 2 for the higher
bid. Each requires `ErrNonceTooLow`. The assertions behind `paid`
compare the sender's exact debit with execution and blob charges at
the importing chain's prices.

The [model](alignment/PeerPoolTrace.tla) reuses the two-pool selection
and mining actions. The [Rust fixture](alignment/resubmit.rs) captures
the pre-landing accounts, both signed blob transactions, the peer's
pending hash and the actual receipt in a temporary directory. It
skips refused fee estimates for this comparison. Events 10 and 6 of
the landing trace identify the peer's transaction and the winner.
The [Go fixture](alignment/testdata/peer_pool_test.go) puts the peer's
version into the pinned geth blob pool and imports a block containing
the winner, alone or with two empty descendants. The fixture calls
`Sync` once at the common parent before queuing the transaction to
ensure the pool has subscribed to head changes. After import it waits
for the notification to update the pool. It checks the sender balance,
nonce and checkpoint hash at the parent. After import it compares the
receipt, event payloads including `Landed`, gas use, blob gas use and
new checkpoint with the capture. The two repeat submissions come from
the test, outside the transaction manager.

The Go module comes from the same revision as the lander. Its
`taiko-geth` dependency runs an isolated development chain. The
fixture reconstructs the parent height, timestamp and contract state
with a synthetic history. The new headers, block hashes and fee
prices can differ from Anvil's. The Inbox reads the reference hash
from this new history, so the verifier statement can change even
when the signed transaction stays the same. The mock verifier accepts
that statement without comparing its hash. Depth three describes a batch of
blocks, with no finality claim. This checks local import and pool
behavior. The [reorg comparison](#does-the-orphaned-blob-transaction-return)
adds a head change. Network propagation and proof verification remain
open.

#### Can a stored receipt precede head selection?

Yes. Run the [same command](#what-does-the-other-pool-keep-after-import)
and compare the `ETNA` and `ETNA_HEAD` rows for `[2,2,3]`.
The first run calls `InsertChain` on the entire segment. The second
starts on a fresh chain. It calls `InsertBlockWithoutSetHead` for the
landing and then for each empty descendant. Only after executing all
three does it call `SetCanonical` once on the last block.

| Observation                                      | Blocks available by hash | Checkpoint by hash | Checkpoint at head | Committed nonce | Held | Receipt at head |
| ------------------------------------------------ | -----------------------: | -----------------: | -----------------: | --------------: | ---: | --------------: |
| Before execution                                 |                        0 |                  — |                  2 |               0 |    2 |               0 |
| Execute the landing                              |                        1 |                  4 |                  2 |               0 |    2 |               0 |
| Execute the first descendant                     |                        2 |                  4 |                  2 |               0 |    2 |               0 |
| Execute the second descendant                    |                        3 |                  4 |                  2 |               0 |    2 |               0 |
| Select the last block and observe the pool reset |                        3 |                  4 |                  4 |               1 |    0 |               1 |

Each new event 5 falls between events 1 and 2. The first twelve fields
keep the canonical view and the pool observation. Four additional
fields describe the candidate chain. Read them as the number of stored
blocks, the receipt version in the first block, the sender nonce delta
and the checkpoint height at the last stored block. Before execution
the four fields are zero placeholders. After the first execution the
receipt by hash already identifies the original transaction, and the
nonce delta at the candidate is one.

A stored receipt by **block hash** is different from a receipt lookup
by **transaction hash**. The Go fixture checks the canonical transaction
index for both hashes at every observation. It finds neither transaction
before selection. Afterwards only the winner resolves, and
`GetCanonicalReceipt` must identify the landing at the same height.
The [transaction manager](https://github.com/base/base/blob/5f281faa8d799ed07b08ef8a25517c40c71dce85/crates/utilities/tx-manager/src/manager.rs#L1754-L1830)
also checks the receipt's block hash against the block at that height.
The split run exercises the geth lookups locally. The separate Anvil run
executes the manager.

The [model](alignment/PeerHeadTrace.tla) observes the existing
`PrepareImport` steps. Its peer retains the parent checkpoint until
`ImportHead`. The [driver](alignment/peer_pool.py) compares the extended
histories in both directions. Remove the execution rows and the four
extra fields. All remaining observations must match direct import,
including the two rejected resubmissions.

The fixture calls the local chain methods used by geth for payload
execution and head selection. It supplies the selection itself. This
test leaves Engine API transport, consensus and finality outside the
comparison.

#### Can a proof survive an L1 reorg?

It depends on **which landings survive**. Consider a proof covering
`(p, h] = (2, 4]`. On A the Inbox has settled through 2. Both choices
below for B contain the same execution block and Comet block at 3.
They also share the proof's L1 reference. Only one has a landing at 2.

| B before submission | What the contract finds           | What the sender can do                                 |
| ------------------- | --------------------------------- | ------------------------------------------------------ |
| 0 → 2 → 3           | Parent 2 and a matching leaf at 3 | Reuse the full proof. The new record at 4 points to 3. |
| 0 → 3               | No record at 2                    | Build a new batch extending 3.                         |

The [Inbox checks the parent](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L445-L465)
before checking the interior leaf. The [runner's range and cut check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L297-L354)
can pass on both branches. On the second branch, an estimate against B
returns `MissingParentLanding`. The [sender maps it to a stale job](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L147-L161).
No transaction has been sent at this point.

Run both commands with the [peer import prerequisites](#what-does-the-other-pool-keep-after-import).
Use the same revision for the contracts, Go dependency graph and Rust client.

```sh
pin=7de6b358ee250178aa9e867efa6304ca6768b9a6
python3 alignment/lander_reorg.py "$TLA2TOOLS_JAR" --revision "$pin" --traces
python3 alignment/reorg.py "$TLA2TOOLS_JAR" --revision "$pin" --traces
```

In the [first comparison](alignment/lander_reorg.py), watch inputs
`[1,2]` and `[1,3]`. An estimate has already succeeded on A. The
[fixture](alignment/lander_reorg.rs) holds the reply, changes the branch
and lets the same runner continue. The first submission on B can now cost
a fee even if no new checkpoint is written.

| B                             | First receipt on B          | Next step with the saved proof          | Total proof requests | Sender nonce increase on B |
| ----------------------------- | --------------------------- | --------------------------------------- | -------------------: | -------------------------: |
| 0 → 3                         | Missing parent              | Estimate fails, rebuild from 3 and land |                    2 |                          2 |
| 0 → 2 → 3                     | Out of gas in a nested call | Estimate again and land                 |                    1 |                          2 |
| 0 → 3, larger first limit     | Missing parent              | Estimate fails, rebuild from 3 and land |                    2 |                          2 |
| 0 → 2 → 3, larger first limit | Success                     | Wait                                    |                    1 |                          1 |

In one run at the default revision, the original limit on both paths
was 168,571. The control adds one eighth to the first successful quote
in a fresh run. The retained-parent transaction used 171,132 out of
189,642 gas. The missing-parent call reverted after 44,025 out of
189,628 gas. Quotes and gas use can vary between runs. The fixture checks
the signed limit, call trace, receipt and actual balance change, including
the blob fee. The [model](alignment/LanderReorgTrace.tla) allows either
gas outcome for the retained-parent overlap. These numbers depend on
the test verifier and chain state. They cannot size a production margin.

The first input is the switching point. Use 0 while the proof is
outstanding, 1 after the quote, or 2 after `Settled`. The second input
selects B's landing endpoints after 0, in order `[]`, `[2]`, `[3]`,
`[2,3]`, `[4]` and `[2,4]`. For timing 2 the old receipt disappears
and the process still counts its earlier work. If B has reached 4,
the next poll reads B and waits. Otherwise it requests a new proof
from B's checkpoint. Only transactions on B count towards the final
nonce and balance deltas.

This is the cost of moving the switch while holding those six choices
of B fixed. Count the runner's transactions on B only, using the
original quotes. Each row covers six schedules.

| Switch point          | Schedules with a second proof request | Successful sends on B | Paid reverts on B |
| --------------------- | ------------------------------------: | --------------------: | ----------------: |
| Proof outstanding     |                                     2 |                     4 |                 0 |
| Quote returned on A   |                                     2 |                     4 |                 5 |
| Receipt returned on A |                                     4 |                     4 |                 0 |

The five reverts came from a frontier below 2, a missing parent,
an exhausted gas limit and two already covered batches. The larger
quote control above changes only the gas outcome. After a receipt
on A, the runner starts a new job whenever B is still below 4, even
if the old proof could have worked. These are counts on selected
histories. They give no estimate of their frequency on Ethereum.

The [pause rule](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L17)
leaves `land` available. [The later clarification](https://github.com/taikoxyz/taiko-mono/pull/22624)
explicitly includes saving checkpoints on a paused SignalService.
In the `lander_reorg::paused` control, the owner pauses both proxies on
the shared prefix before the fork. The owner also sends landings, so the test measures
its starting nonce and balance after both pause transactions. It repeats
the two histories ending at 3 at each switch point.

Read `ETNA-PAUSE` as `timing path event poll inboxPaused signalPaused signals`.
Both flags must stay at 1. At each observation the
[reader](alignment/three_evidence.rs) pins both contracts to the same
canonical block hash. It checks the stored root for every landing and
requires the checkpoint to be absent at every skipped height. The
positive heights in `signals` must match `records` below. This control
compares the same model histories with constant pause flags. See the
[separate staking check](#what-still-runs-when-staking-is-paused) for L2.

Rows contain `timing path event poll p h proofs attempts estimates missing
sends receipt outcome tip records parent nonce paid`. Events 1–4 mark
a proof request, a held quote, B selection and the end of a poll.
Receipt codes 0–5 mean none, success, invalid range, missing parent,
already settled and gas exhaustion. Outcomes 0–4 mean in progress,
waiting, rebuild, settled and retryable transaction failure. The
`records` mask uses bit `h-1` for each positive landing height.
`paid` records whether the sender spent anything on the selected branch.

Anvil restores a saved parent and constructs a different suffix. Its
synthetic finalized tag moves with the test clock. The fixture checks
the shared reference again before any B reader starts. It uses a mock
verifier bound to the expected statement. The model applies the
original ordering rules to each branch separately and keeps the app's
finalized cut fixed. No finalized checkpoint rolls back in the model.
This exercise covers a change of the lander's latest view. It does
not simulate Ethereum finality or a proving backend.

#### Does the orphaned blob transaction return?

In the [second comparison](alignment/reorg.py), geth selects A, executes
a sibling B and then selects B. A includes a signed landing in its
first block. B can omit it, include the same transaction or include
the other fee bid. The [model](alignment/ReorgTrace.tla) distinguishes
a stored transaction from a canonical receipt. Even the same hash at
the same block number can move to a different block hash.

When B is empty, compare `ETNA_REORG` rows for `[2,2,1,0]` and
`[2,4,1,0]`. The peer first held the higher bid in both tests.

| Winner on A  | Immediately after selecting empty B          | Explicit offer of A's signed transaction with its sidecar |
| ------------ | -------------------------------------------- | --------------------------------------------------------- |
| Original bid | Empty pool, pending nonce back at the parent | Accepted                                                  |
| Higher bid   | Higher bid pending again                     | Already known                                             |

The [pinned blob pool](https://github.com/taikoxyz/taiko-geth/blob/8a71a2ecb3b7/core/txpool/blobpool/blobpool.go#L850-L880)
needs the sidecar for the **specific transaction hash**. Matching
sender, nonce and publication data did not suffice. In the 12 empty-B
cases the pool restored four transactions on its own. It accepted the
other eight on explicit resubmission. These counts describe the chosen
inputs. They say nothing about how often a live peer has the sidecar.

The [Go fixture](alignment/testdata/peer_reorg_test.go) waits for the
pool to process the actual head change. It checks ancestry, receipts,
nonce, balance, pending sidecar and Inbox state. The first four inputs
are `prefix route depth branch`. [Routes 2–4](#what-does-the-other-pool-keep-after-import)
select the winner and peer bid. Depth is 1 or 3 on both branches.
Branch codes 0–2 select empty B, the same winner or the other bid.
Events 1–4 mark the parent, A, execution of B and selection of B.
Only an empty B has event 5, the explicit offer. After the event read
`head held receipt receiptBranch nonce pendingNonce paid tip storedA
storedB submit`. Head and receipt locations use 1 for A and 2 for B.
Receipt location 0 means absent. Submission codes 1 and 2 mean accepted
and already known. The [peer import limitations](#what-does-the-other-pool-keep-after-import)
still apply. No other peer or automatic rebroadcast by the sender is
required by this test.

#### Can a successful snapshot be behind the new head?

Yes. Read the height on A, switch to a longer B, then resolve that
height to a hash. The hash belongs to B and may already be two blocks
behind its head. All five Inbox reads can succeed there.

The same command runs [the Rust reader](alignment/snapshot_reorg.rs)
against [geth's in-process RPC handler](alignment/testdata/fork_rpc_test.go).
The [client](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/l1.rs#L64-L106)
first asks for the head number, then a hash at that number. The
fixture moves the head after 0 through 7 replies. Each contract
call specifies the same hash and requires it to remain canonical.
The fixture compares the requested method, ABI input and block selector
with the block read directly from geth. A second snapshot uses the
same source with B stable.

| Switch after | First read                                                                         |
| ------------ | ---------------------------------------------------------------------------------- |
| 0 replies    | Current B head                                                                     |
| 1 reply      | B at A's height, or a retryable missing block if B is shorter                      |
| 2–6 replies  | The next view fails on A's old hash. Even an already read checkpoint is discarded. |
| 7 replies    | Complete A snapshot. B can be current before the caller sees the result.           |

For `[2,2,1,1,3,1,1]`, A contains the landing at depth 1. B contains
it at depth 3. The first snapshot returns 2 at depth 1 on B, then the
second returns 4 at its tip. In a separate `ETNA-SCAN` replay of the
same schedule, the actual runner requests a proof for `(2, 4]`,
rechecks the tip, returns `Rebuild` and waits on the next poll.
Switch before the first call and the runner waits immediately, with
zero proof requests. The same contrast holds with prefix 0. Neither
case calls the sender. These four controls count calls to a test proof
provider. They make no claim about proving time, cache hits or costs.

The [projection](alignment/SnapshotReorgTrace.tla) starts each row
with the first four reorg inputs, B depth, delayed landing flag and
number of replies before selection. Then read
`attempt calls number pin seen result tip`. The number is relative to
the common parent. Pin codes 0–3 mean missing, A, B head and a lower
block on B. Compare `seen` (the checkpoint response so far) with
`tip` (the returned snapshot). Both use 5 for absent, since 0 is a
real checkpoint. Results 1–3 mean success, missing number and lost
canonical hash. The fixture supplies a common finalized reference for
the additional runner replays. The app's finalized cut is outside this
RPC comparison.

#### What changes when B becomes final?

Keep the same geth process and compare two readers. The lander takes
a snapshot at the latest head. The node fetches the finalized header
and verifies the Inbox account and storage proofs against its state
root. The [proposal builder](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/prepare.rs#L94)
and the [startup trust check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L189-L207)
both use that L1 tag.

Find `[2,2,3,1,3,1]` in the `final_reorg` rows from
[the second command](#can-a-proof-survive-an-l1-reorg). Both branches
extend the same finalized parent P. The transaction lands in A1 and
again in B3. The latest L2 height is 4 throughout.

| Observation      | Latest L1 | Final L1 | Final L2 | Landing parent | A1        | A3        | B3        |
| ---------------- | --------- | -------- | -------: | -------------: | --------- | --------- | --------- |
| Before selection | A3        | P        |        2 |              0 | Pending   | Pending   | Pending   |
| Select B         | B3        | P        |        2 |              0 | Pending   | Pending   | Pending   |
| Finalize B1      | B3        | B1       |        2 |              0 | Off-chain | Pending   | Pending   |
| Finalize B3      | B3        | B3       |        4 |              2 | Off-chain | Off-chain | Canonical |

[The node's height and hash check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/l1/source.rs#L505-L538)
returns `NotFinal` above the finalized number. Even when A1 is known to
be off-chain, this function still defers A3. Only `Canonical` confirms a
block. The [full finalize path](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L494-L521)
also checks the timestamp and can exclude an impossible header earlier.

The [Rust comparison](alignment/final_reorg.rs) calls both RPC sources,
verifies the raw header and anchor, and decodes the landing record from
a second proof under the same state root. That proof also covers the
five generation words. The [storage rules](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L945-L946)
key slot 257 by landing height and slot 258 by generation.
[The client](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/l1/layout.rs#L25-L44)
uses the mapping keys made explicit in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624). The test
checks both block hashes, the landing parent and the anchor age limit.
The start block number must be positive and at most the finalized L1
height. The initial fallback key hash must match slot 255. The five
words of generation zero must stay identical as
the landing changes. No recovery or key update occurs here. The fixture
controls finality explicitly. The intermediate read on three-block
branches is a test schedule. Ethereum can advance the tag by more than
one block at a time.

A [second pass](alignment/final_anchor.rs) runs the same inputs on a
fresh geth instance. The driver adds a test module to a temporary copy
of the ABCI crate. It calls `own_anchor` and `read_anchor`, then observes
`confirm_anchor` across the switch. It drops the A wait when choosing B
and keeps one B wait alive as finality advances. These are separate
calls. The test does not change the anchor of a decided block. For an
existing wait that keeps seeing a conflict, see the [confirmation
window](#why-can-an-anchor-above-the-finalized-head-still-cause-a-halt).
No L2 block is proposed or executed.

Look at the last column in `final_anchor::follow`. It counts reads of
the finalized header during confirmation. The first window on B gets
six reads in six seconds of simulated time. For a three-block B, the
next window at B1 gets two. Restarting the wait would reset the backoff
and yield six again. One read suffices at the final tip. The
[retry schedule](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/mod.rs#L58-L62)
is specific to this implementation. TLA+ supplies the expected verdicts.
[Python](alignment/final_reorg.py) checks the retry counts separately.
Simulated time supplies no estimate of live latency.

[Each row](alignment/FinalReorgTrace.tla) starts with the first six
snapshot inputs, then `event head latest finalDepth checkpoint parent
oldFirst oldTip newTip`. The last three fields use 1 for pending, 2 for
canonical and 3 for off-chain. A one-block B ends at event 3. A
three-block B adds event 4. Depth counts L1 blocks from P. The landing
height and its parent count L2 blocks. The ABCI rows have the same
six inputs, followed by `event finalDepth checkpoint oldFirst oldTip
own confirmation reads`. The two current-head checks use 1 for pending
and 2 for confirmed.

#### Can a recovery disappear before finality?

Yes. A lander can stop on a recovery that never becomes final.
The [lander](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/l1.rs#L60-L87)
reads the latest Inbox. [Genesis](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/generation.rs#L146-L158)
uses the node's finalized L1 view. The [chain ID check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/batch.rs#L73-L90)
can therefore fail while the app still uses the correct finalized generation.
The [run loop](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L111-L128)
returns a non-retryable `Safety` error in that case.

Run [the second command](#can-a-proof-survive-an-l1-reorg) and look
for `recovery_reorg`. Each input names the shared L2 checkpoint,
the plan for A and the plan for B. Both branches extend finalized P
by three L1 blocks. Compare these cases with checkpoint 2.

| Input     | A3, final P                     | Select B3, final P                       | As B becomes final                              |
| --------- | ------------------------------- | ---------------------------------------- | ----------------------------------------------- |
| `[2,2,0]` | A1 recovered. The lander exits. | A fresh worker reaches the sender on B.  | Genesis stays at generation 0.                  |
| `[2,0,1]` | Proof requested on A            | B3 recovered. Rebuild, then exit.        | Only B3 moves genesis to generation 1.          |
| `[2,0,7]` | Proof requested on A            | B invalidates nonce 0. The job survives. | B2 reverted. The recovery nonce stays at 1.     |
| `[2,0,4]` | Proof requested on A            | B landed to 4 and recovered at 4.        | B1 moves the cut. Only B3 moves the generation. |

The same branch switch feeds two separate checks.

- At each of five observations a fresh [quiet worker](alignment/recovery_reorg.rs)
  uses the chain ID and start height from finalized genesis. Code 1
  requires a completed `Waiting` step and a second Comet poll in a
  separate run. Code 2 requires a non-retryable chain ID mismatch from
  both the single step and the loop. This distinguishes waiting from a
  temporary error followed by a retry.
- The [active worker](alignment/recovery_work.rs) has generation-zero
  decisions through 4. If A allows a job, the fixture switches to B
  before returning the test proof. The [recheck](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L322-L346)
  compares the generation and range, independently of authorization
  cancellation. If A stopped the worker before a job, the test explicitly
  starts a new one on B. The test sender compares the entire prepared
  batch with the proof request and checks the test proof bytes. It then
  returns a controlled error without broadcasting.

This is the [documented stop on a different chain](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/README.md#L203-L205).
The exited process cannot observe B on its own. This test models no
automatic restarts. The [operator procedure](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/docs/governance-recovery.md#L3-L8)
starts after recovery has become final.

**Which keys does the new generation use?** Compare plans 10 and 13.
Both install list 2 in B1, recover in B2 and finish with list 3.
In both cases the [record](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L285-L311) fixes list 2 for genesis.
Only the block containing the last key update changes.

| B plan | At the end of B2              | At the end of B3           | Source of the genesis list at B3 |
| ------ | ----------------------------- | -------------------------- | -------------------------------- |
| 10     | Recover, then install 3 in B2 | No change                  | B1 event on the selected branch  |
| 11     | Recover, then install 3 in B2 | Restore 2                  | Current list                     |
| 12     | Recover, then install 3 in B2 | Recover again with nonce 1 | Current list 3 for generation 2  |
| 13     | Recover with list 2           | Install 3                  | State at the end of B2           |

In plan 10 a historical call at B2 already returns list 3. The
[reader](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/generation.rs#L110-L123)
must [scan events](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/fallback.rs#L28-L65).
With A plan 9, both siblings have the same key update transaction at
height P+1. [The geth fixture](alignment/testdata/fork_rpc_test.go)
checks the response against canonical receipts. Rust checks the B1
hash, range, topics and decoded list. At all 24 observations requiring
events, an additional read omits the event and requires
`FallbackKeysUnavailable` for the recorded hash. Restoring the event
and retrying at the same finalized head must reproduce the full document.

**Reading the rows.** The [model](alignment/RecoveryReorgTrace.tla)
uses [the same recovery rules](RecoveryRules.tla) as settlement.
A uses plans 0, 2 or 9. B uses plans 0 through 13. In plan order they
are `--- --R R-- LR- LRC IRN RRN IR- RK- K-R KX- KXK KXN KRJ`.
Each character is one L1 block. A dash is empty. L lands to 4. I cancels
nonce 0. R requests recovery at the shared checkpoint with nonce 0.
C uses the new checkpoint 4 and N uses nonce 1. K and J install lists
2 and 3. X executes R followed by J in the same block.

| [Fields](alignment/recovery_reorg.py)   | Meaning                                                           |
| --------------------------------------- | ----------------------------------------------------------------- |
| `prefix old new event`                  | Input and observation at A/P, B/P, B/B1, B/B2 or B/B3             |
| `tip era nonce wrote fixed`             | Latest L2 cut, generation, recovery nonce, writer depth and list  |
| `depth checkpoint generation auth live` | Final L1 depth, L2 cut, generation, recovery nonce and live list  |
| `start recovery initial`                | Finalized generation's start height, writer depth and fixed list  |
| `receipt`                               | Final block at this depth. 0 prefix or empty, 1 success, 2 revert |
| `runner lookup`                         | Quiet worker result and list source. 1 current, 2 writer, 3 event |
| `work`                                  | Active worker at A and selection only. Later observations use 0.  |

Writer depths count L1 blocks after P, with 0 for the deployment
record. Work codes on A are 1 for a pending proof and 2 for exit.
After selection, 3 reaches the sender with the pending job. Codes 4
and 5 rebuild and then exit or wait respectively. After an explicit
restart, 2 exits, 6 waits and 7 reaches the sender with a fresh job.

The [execution fixture](alignment/testdata/recovery_rpc_test.go)
checks transaction order and receipt status. Reverted calls spend an
account nonce. They leave the Inbox nonce and generation unchanged.
The test checks all five record words through generation 2, including
empty future slots, plus the recovery nonce at slot 259. It checks the
genesis fields and compares the UTC timestamp separately. It reuses
client constructors for the domain, validators and consensus parameters.

These owner calls test the [execution and record rules](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L503-L514).
Singleton lists are distinct fixtures for checking identity.
They do not model [governance approval or quorum readiness](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L493-L496).
The common prefix uses captured state with regenerated headers.
Generation zero uses its stored timestamp. The fixture supplies no
earlier event archive. It controls L1 selection and finality, Comet
responses and proof completion. It never reverts a finalized block,
launches a supervisor, signs a vote or executes the first new L2 block.
Weak fairness covers completion of this finite schedule only.

#### When does the old node notice a recovery?

A lander can exit on A. A generation-zero node watching its own
[finalized L1 view](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L476)
keeps running until it actually reads a superseding generation. A
temporary read failure [preserves the last result](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522).
The [30-second interval](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L27-L29)
is a client choice. It applies [after a match](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L149).
A node still catching up tries again on its next tick.

Run [the second command](#can-a-proof-survive-an-l1-reorg) and find
`recovery_node::` rows. [The projection](alignment/RecoveryNodeTrace.tla)
adds one input to each [fork plan](#can-a-recovery-disappear-before-finality).
Set it to 1 to withhold the running worker's finalized header once
at second 1, or 0 to return it. The local app has committed only height 0.
Compare `[0,2,6,1]` with `[2,2,6,1]`. Both switch to B, where two recoveries
succeed at the same retained L2 height. A call with the old nonce fails
in between.

| Second | Finalized view | Matched at 0                        | Catching up to 2             | Offline generation-zero home |
| -----: | -------------- | ----------------------------------- | ---------------------------- | ---------------------------- |
|      0 | P on A, G0     | Ready                               | Catching up                  | Resumes                      |
|      1 | P on B, G0     | Missing header, keeps match         | Missing header, keeps target | Resumes                      |
|      2 | B1, G1         | No read                             | Halts and records G1         | Refuses to start             |
|      3 | B2, G1         | No read                             | Stopped                      | Refuses to start             |
|      4 | B3, G2         | No read                             | Stopped, evidence still G1   | Refuses to start             |
|     30 | B3, G2         | Ready with the previous match       | Stopped                      | Refuses to start             |
|     31 | B3, G2         | First successful retry, halts on G2 | Stopped                      | Refuses to start             |

[The Rust test](alignment/recovery_node.rs) keeps the running and offline
homes separate. Each new generation gets its own empty directory.

- The [worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L254-L280)
  runs on a paused Tokio clock. The test checks every tick until halt or
  second 31, including the RPC log between samples. It compares the
  internal status with the serialized `/status` reply on success.
  A failing worker cannot answer another query. The test reads its actual
  target before returning the error, checks the halt callback and durable
  evidence, then attempts to reopen the same home.
- The offline home calls [`App::open`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L176-L217)
  at each sample with an available L1 reader. A superseded home
  [refuses to start](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L247-L269),
  withdraws the published start and records no fatal evidence.
- At each new finalized generation an empty home installs its start.
  The test checks the saved state, fallback keys, validators, genesis
  document and first match at the retained height. The old Comet hash
  remains in the landing record. The new app has no previous Comet block.

For a control, keep the missing read and change B to plan 3. In
`[0,2,3,1]` the landing advances the checkpoint to 4 but the recovery
fails. The retry at second 31 moves the worker from `Ready` to
`CatchingUp` without a halt.

The workers in all 84 pairs end in the same phase. Their last targets
can differ. In `[0,2,4,0]` the worker learns of the landing at height 4
and halts on G1 at second 4. In `[0,2,4,1]` it misses the landing and
halts on G1 at second 31 with its last target still at 0. In both runs
the [fresh installation](alignment/recovery_node.rs) retains block 4
and publishes a genesis with initial height 5. The old worker's target
does not determine where the new generation starts.

After the four inputs, each [row](alignment/recovery_node.py) gives
`event checkpoint generation phase depth target read evidence offline installed cut`.
The event indexes the seven rows above. The first two outputs after it
describe the chain. Depth and target describe the worker's last L1 pin
above P and its L2 height. Phase and offline use 1 for ready, 2 for
catching up and 3 for halt or refusal respectively. Read is 0 for
none, 1 for success and 2 for the missing header. Evidence records the
first superseding generation observed by the worker. Installed and cut
describe a new installation at this sample. An installed generation of
0 means no installation, even when 0 is a valid cut.

#### What if the L1 reader is behind the recovery block?

A recovered home can be ahead of its new L1 reader. The node waits
[below the block that wrote its generation](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L215-L234).
The [fixture](alignment/recovery_lag.rs) executes the same signed inputs
on two private geth instances and checks the hashes for P and every block
of A and B. Each instance selects B and advances finality in order.
Changing readers never moves a finalized header on either chain.

Look for `recovery_lag::` in the same output. The inputs are
`prefix old new writer behind release`. The last three values are L1
depths above P. In `[2,9,12,2,1,3]` the first reader installs G1 at B2.
The second reader has finalized only B1. The [same startup attempt](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L207-L225)
reads B1 at 0 and 100 ms and has no published start. Before the next
[retry](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L631-L653)
at 300 ms, advance the second reader.

| Release | Reopening the saved G1 home   | Already open G1 app before its first match |
| ------- | ----------------------------- | ------------------------------------------ |
| B2      | Republishes original genesis  | Matches G1 at the retained height          |
| B3      | Refuses without marking fatal | Records the superseding G2 and halts       |

[The model](alignment/RecoveryLagTrace.tla) orders two waits and one
retry. Rust checks the startup times and the anchor proof request on
each attempt. It calls the running app's refresh directly at those
three points. The one-second worker timer belongs to the previous test.
Each [row](alignment/recovery_lag.py) appends
`event stored cut depth generation phase target evidence cold published`.
The two pairs describe the installed home and the second reader.
Phase and cold use 0 for acquiring or waiting, 1 for ready and 3 for
halt or refusal. Target gives the matched L1 depth, evidence the
superseding generation and published the cold home's start flag.

Both tests use captured L2 headers with `MockEngine`, local stores and
a controlled L1 schedule. They exercise no live EL sync, validator
signing or supervisor. A retained `Ready` result describes the last
match. These checks establish no bound on detection with competing
requests, continued outages or a different polling schedule.

#### What can FilePV sign before the retry?

Run the [timed comparison](alignment/recovery_vote.py) and look at
**432** and **462**. Both last matched checkpoint 40 and both show
disk code 3 at shutdown. The signatures differ.

```sh
python3 alignment/recovery_vote.py "$TLA2TOOLS_JAR" --traces
```

| Mode | What the validator sees at 45                                                      | Last signed message after exit |
| ---- | ---------------------------------------------------------------------------------- | ------------------------------ |
| 462  | The builder already sees G1. The app rejects the placeholder.                      | Nil prevote                    |
| 432  | The proposal carries a canonical G0 anchor. G1 becomes final before the verdict.   | Block prevote                  |
| 492  | As in 432, through FinalizeBlock. The block store has 45 and the app still has 44. | Block precommit                |
| 502  | As in 492, through local ABCI Commit at 45.                                        | Block precommit                |

The initial refresh at step 3 matches 40. The launcher installs the
key at step 14. The [fixture](alignment/recovery_vote.rs) then releases
the worker timer. Compare two failures on the first released callback
in **432**.

| Failed request                  | First callback    | Next callback that reads L1 | Reopened FilePV |
| ------------------------------- | ----------------- | --------------------------- | --------------- |
| Finalized L1 number (46)        | Ready at 40       | 31, halts on G1             | Block prevote   |
| Landing record at block 68 (50) | Catching up to 42 | 2, halts on G1              | Block prevote   |

The first failure preserves the last match. Callbacks 2 through 30 make
no L1 request (step 47). The second failure comes after adopting 42.
The target already has the EL hash and still lacks the CometBFT hash.
The [backoff](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L166)
applies only while matched. An installed key stays with CometBFT under
[SYNC-9-6a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522).
Both runs deliver the proposal and vote before the next L1 read by the
worker. A proposal can still use L1 independently.

A retry either observes G1 and halts (29) or matches G0 (48). For
the latter compare **452**. After 46 the worker fetches the anchor
and the landing record in one callback. After 50 it only needs the
record. The test checks the Inbox address, L1 block, record slots and
generation start word in the worker's own calls. Two controls, 352
and 412, also run without a failure and halt on the first callback.

At 49 the [driver](alignment/testdata/owner_test.go) reopens FilePV
after the launcher exits. It verifies the signature and decodes the
stored message. Events 35 through 40 identify the prior precommit at
44, a proposal at 45, a nil or block prevote and a nil or block
precommit, in that order. Six modes that halt leave a local Commit
at 45 on both failure paths. Five commit after recovery. In 522
the Commit comes first. G1 keeps checkpoint 42 in all six. The
stable control 532 commits at 45 and continues on G0.
[The separate Inbox comparison](#from-a-block-prevote-to-local-commit-and-settlement)
covers settlement.

[The projection](alignment/RecoveryVoteTrace.tla) adds three columns to
[the admission rows](#trust-refresh-between-proposal-and-prevote).
`second` counts released one-second callbacks. `reads` counts callbacks
that reached L1. `evidence` advances from 0 to 1 on a persisted halt
and to 2 only after `App::open` refuses the same home. After EOF the
head and target carry forward the last status. Remove steps 46–50
and the three columns to compare with the 22 admission histories.
Only the 15 record failures change the earlier observations.
From step 50 until the next poll the app reports an unmatched 42
instead of a matched 40. The halted rows keep that target.

This comparison uses stock CometBFT with one validator, an ABCI worker
on a paused Tokio clock, a mock L1 and a mock EL. G1 preserves the
proposal's earlier L1 block in 432, 492 and 502. No fork switches in
this test. The schedule fixes where consensus waits and supplies no
wall-clock bound on signing or detection.

#### Who commits when the validators stop at different times?

Follow **`2 3 2 2 2`**. A proposes block 45 on G0 and prevotes it.
G1 then becomes final on L1 at the same checkpoint, 42. The proposal
still carries its earlier G0 anchor at L1 block 68. B and C process
it before their trust polls read block 69.

```sh
python3 alignment/recovery_quorum.py "$TLA2TOOLS_JAR" --traces
```

The five inputs are the power profile, three poll times in A, B, C
order and the delivery route. Profile 1 gives each validator one vote
of equal weight. Profile 2 gives them 1, 2 and 3 units of power.
Stopped keys remain in the denominator. Read these four observations
from [the trace](alignment/RecoveryQuorumTrace.tla) for the example.

| Step | What reaches A                       | What persists                                                |
| ---: | ------------------------------------ | ------------------------------------------------------------ |
|    5 | Only A and C's prevotes, exactly 4/6 | B and C saw all three prevotes and signed block precommits.  |
|    6 | No new vote                          | B and C each record a halt on G1.                            |
|    7 | B and C's block precommits, 5/6      | A signs nil and commits 45. B and C remain at 44.            |
|    8 | A's own poll reads G1                | A halts too. All three apps refuse to reopen the old stores. |

Why can A do both? On a block precommit quorum, CometBFT
[enters precommit before commit](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2381-L2398).
Without a local prevote quorum it
[signs nil](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1498-L1510).
The seen commit verifies with B and C alone. Change the profile to 1
and their two signatures are exactly two thirds, so nobody commits.
Keep profile 2 and change the route to 4. Now A also misses B's
precommit. A collector can verify the commit but no app applies 45.
None of these local outcomes advances the recovered checkpoint.

The [driver](alignment/recovery_quorum.py) takes only the five inputs
from TLC. A second run generates the same grid in Rust and sends the
actual observations back to TLC. To read another row, use these rules.

- Steps 1 and 3 cover A's proposal and prevote, then the peers' prevotes.
  Steps 5 and 7 deliver prevotes and precommits. Poll times 0 through 3
  run at steps 2, 4, 6 and 8 respectively. Only B and C can poll at 0.
  With all three inputs at 4 the chain stays on G0 and all poll at step 8.
- Route 0 delivers votes already sent, even after the sender stops.
  Route 1 omits votes from senders already stopped at each delivery.
  Routes 2, 3 and 4 withhold only B's prevote, precommit or both from A.
  Routes 5 through 9 change only the order of precommit delivery.
- After `step`, `halted`, `prevotes` and `precommits` track stopped
  workers and block signers. `shared_votes` and `shared_commits` identify
  signers at a passive collector. `vote_qc` and `commit_qc` indicate
  support above two thirds there. `applied` identifies stores
  that committed 45. `a_votes` and `a_commits` read A's local block votes.
  Identity masks use A = 1, B = 2, C = 4. The separate `a_nil` bit records
  the signed nil precommit. It contributes no power to the block.
  `saved_a`, `saved_b` and `saved_c` identify the block signers in each
  node's local commit for 45. Zero means that node has no saved commit.

The [Go fixture](comet/testdata/recovery_quorum_test.go) drives stock
CometBFT round zero with three FilePVs. It verifies the common BlockID,
each last signature and each saved commit. The [Rust fixture](alignment/recovery_quorum.rs)
checks three ABCI stores, EL heads, L1 reads and persisted halt causes.
Physical heights 3 and 6 stand for 42 and 45. The committee change
at height 4 takes effect at 6. The prefix uses fixture state and mock
L1 and EL data. The driver schedules each poll explicitly and stops
driving a peer after its worker exits. This excludes live gossip,
later rounds and [signing during launcher shutdown](#votes-between-abci-disconnect-and-launcher-exit).

#### Which L1 child controls the vote?

Look for `Replacement` in the same command's output. The sixth input
is the generation of the first child of L1 block 68. After A prevotes,
all three apps see that child at 69, then a sibling at the same height.
Only the sibling becomes final. Both point to the same L2 checkpoint, 42.

| Inputs        | First child | Selected child | What the validators do                            |
| ------------- | ----------- | -------------- | ------------------------------------------------- |
| `2 4 4 4 0 1` | G1          | G0             | All three commit 45 and stay on G0.               |
| `2 3 2 2 2 0` | G0          | G1             | B and C stop first. A commits 45 before it stops. |

At both unfinalized tips the app returns `L1Pending` for anchor 69.
The first trust poll moves the target from L1 block 66 to 68. The
next reads only the finalized block number and keeps that target.
Once 69 is final, the anchor read succeeds. Each worker polls on its
own schedule. The fixture checks both child hashes even when their
state roots match.

The four output fields after the sample number give the latest
generation, finalized depth past 68, finalized generation and a
pending bit for anchor 69. Compare the first three fields with the first
three observations of [the fork trace](alignment/RecoveryReorgTrace.tla)
at prefix 2. Its paths `---` and `R--` keep the generation constant
after the first child. The fixture uses just that child per branch
and expects the anchor to remain pending at depth zero. The comparison
uses the full voting trace for the matching five inputs. These are
two projections of the same run. They do not model a reversal of L1
finality or require the two fixtures to share heights or header bytes.

#### Which signatures does each node save at 45?

Compare **`2 3 3 3 0`** and **`2 3 3 3 9`** at step 7. All three
validators sign the block before delivery. Each has already counted
its own vote. Only the order in which the other precommits arrive
changes. The passive collector sees all three in both runs.

| Route | Precommit order | A saves | B saves | C saves |
| ----: | --------------- | ------- | ------- | ------- |
|     0 | A, B, C         | A B C   | A B C   | A B C   |
|     5 | A, C, B         | A B C   | A B C   | A B C   |
|     6 | B, A, C         | A B C   | A B C   | B C     |
|     7 | B, C, A         | A B C   | B C     | B C     |
|     8 | C, A, B         | A B C   | B C     | A B C   |
|     9 | C, B, A         | A B C   | B C     | B C     |

All three nodes apply 45 in every row. B and C have 5/6 of the power
together. On route 8, B finishes when C's vote arrives. C already
has its own vote and receives A's before B's, so its record includes
A. On route 9, C receives B's vote first and also finishes without A.
The model checks all six orders with each possible set of live receivers
at step 7. Under profile 1 every node needs all three votes in any order.

[CometBFT saves](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1768-L1778)
the votes it has at block finalization. The fixture reads
[each saved commit](https://github.com/cometbft/cometbft/blob/v0.40.1/store/store.go#L332-L345)
by height, verifies it against the same block ID and maps each signature
back to the sender by validator address. The reverse check also swaps
two sufficient signer sets throughout the observed suffix. Both sets
can certify the block. Only one matches the delivery order at that node.

After step 8 the fixture closes and reopens each node's CometBFT
state and block databases. It compares the full state and saved
commit, then verifies the signatures against the stored block.
For a node still at 44 it checks that both the block and commit at
45 are absent. This readback does not restart consensus.

This run ends G0 before a successor can confirm a commit at 45.
For late votes and the difference between a locally saved commit
and a successor's `LastCommit`, see [the successor comparison](#whose-commit-does-134-confirm).

#### When does the EL replace the old suffix?

Continue the example `2 3 2 2 2` above. The old ABCI stores remain set
aside. Give each node an empty ABCI directory and reopen its own EL
database. A still has G0 through 45. B and C have G0 through 44.
The [start decision](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L284-L320)
installs the same G1 start at 42 on all three. Their EL tips still differ.

| Step | Last action                       | G1 app on disk | Canonical EL tips A, B, C | Ready | Pending |
| ---: | --------------------------------- | -------------: | ------------------------- | ----: | ------: |
|    9 | Open, align startup and InitChain |             42 | 45, 44, 44 on G0          |     0 |       0 |
|   10 | Match the retained landing        |             42 | 45, 44, 44 on G0          |     7 |       0 |
|   11 | FinalizeBlock returns             |             42 | 43, 43, 43 on G1          |     7 |       7 |
|   12 | Commit returns                    |             43 | 43, 43, 43 on G1          |     7 |       0 |

Only recovery runs have these four extra steps. The first eight steps
leave the last five fields at zero. From step 9 the earlier fields
retain the final G0 observations. `disk` is the common durable G1 height.
`ready`, `el45`, `el43` and `pending` are identity masks for matched
trust, G0 tip 45, G1 tip 43 and a pending app state. A peer with neither
EL bit still has its old tip at 44. The fixture compares the actual
canonical hashes even when the candidate is already known to the EL.

The [recovery record](alignment/generation.rs) at 69 names the start
and fallback keys. It preserves the earlier G0 landing at 42. The new
app has no G1 Comet block at 42. Its first fresh trust read must recover
the G0 EL and Comet hashes from that landing. The Rust driver has A
prepare the first G1 block and supplies the same decision to each app.
Each app accepts the envelope. The driver checks its EL header hash
against the cached verdict, the `FinalizeBlock` response and the pending
parent. It also checks that the pending Comet hash matches the synthetic
request ID. The EL changes before `Commit` writes the new app state.

The driver assumes the G1 decision. It does not run G1 consensus, restart
CometBFT between steps 11 and 12 or check the recovery authorization nonce
against a contract. See the [first-block restart limitation](#recovery-with-a-live-launcher-and-three-peers)
and the separate [Inbox comparison](#from-a-block-prevote-to-local-commit-and-settlement).

#### Can a lock survive a change of round?

Yes. Compare **`0 4 4 4 1 6`** in the first command with **`0 1 4 6 0`**
in the second. Both start from checkpoint 42 and local height 44.
Both replace the unfinalized child of L1 block 68. G1 becomes final
after step 6. A holds the lock on X and misses the round-one proposal.
C receives A's round-zero prevote before proposing in the first run.
In the second it sees no proof of a prior quorum. The runs also vary
when B learns about the proposal and which votes each peer receives.

```sh
python3 alignment/recovery_rounds.py "$TLA2TOOLS_JAR" --traces
python3 alignment/recovery_fresh.py "$TLA2TOOLS_JAR" --traces
```

The [round model](alignment/RecoveryRoundsTrace.tla) gives A, B and C
powers 1, 1 and 2. Either pair containing C has 3/4 of the power.
The identity masks use bits 1, 2 and 4. For example, 5 means A and C.
Stopped validators keep their weight. Votes already sent can still arrive.

| Step | C receives the old vote                                                                 | C misses the old vote                                             |
| ---: | --------------------------------------------------------------------------------------- | ----------------------------------------------------------------- |
|    1 | A and C prevote X. B times out and prevotes nil.                                        | Same                                                              |
|    2 | A locks and precommits X. B and C each see mixed prevotes and precommit nil on timeout. | Same                                                              |
|    4 | C has the old quorum and reproposes X with `POLRound=0`.                                | C builds Y with `POLRound=-1`.                                    |
|    6 | B learns the old quorum and prevotes X. A prevotes X on timeout.                        | B and C prevote Y. A still prevotes X.                            |
|    8 | A relocks X at round 1. Its `ValidRound` stays at 0.                                    | The B+C quorum releases A's lock. A lacks Y and waits.            |
|   10 | All three commit X.                                                                     | B and C commit Y. A signs nil, sees their quorum and waits for Y. |

The [stock proposer](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1246-L1275)
can reuse X without a second `PrepareProposal`. C still calls `ProcessProposal`
again, with the same Comet ID and execution payload. B needs evidence of
the earlier prevote quorum before it processes X. A
[prevotes its lock](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1384-L1391)
without a second judgment. [CONS-3.4-12](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L118)
keeps the proposal's freshness test independent of a newer finalized L1 head.

The [six inputs](alignment/recovery_rounds.py) are the discarded child's
generation, three poll positions, the delivery route and the confirmation
cutoff. Positions 0–4 poll after steps 2, 4, 6, 8 and 10 respectively.
The control `5 5 5` retains G0 and polls after step 10. Route 0 delivers
X to A. Route 1 lets A's proposal timer expire. Confirmation follows
the named even step and precedes the next poll. The [Go fixture](comet/testdata/recovery_rounds_test.go)
samples the ballot again at each L1 command. The [ABCI fixture](alignment/recovery_quorum.rs)
checks the number of commands and the finalized L1 pin at each judgment.
Before either round-one relay, a separate [vote set](comet/testdata/recovery_quorum_test.go)
collects all signed votes of that type, even if the senders have stopped.
It verifies any block commit with the validators for height 45. No node
receives this combined commit. Each live recipient handles individual
votes and stops receiving them when it decides.

#### What if C never receives the old prevote?

The [fresh proposal model](alignment/RecoveryFreshTrace.tla) takes the
discarded and selected generations, a delivery route, the confirmation
cutoff and a stop flag. With **`0 1 4 2 0`**, C sees G1 before building.
It returns an empty proposal and keeps the pause reason `superseded`.
B reports `placeholder_proposal`. A still prevotes X. The other two
prevote nil, all three precommit nil and nobody applies 45.
The [status reason](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/mod.rs#L416-L432)
can be present while the worker is live and has no fatal evidence.
The later trust poll records the durable halt.

With the cutoff back at 6 the new proposal Y carries the earlier G0
anchor. Compare the [delivery routes](comet/testdata/recovery_fresh_test.go)
with `stop=0`. The table records A's round-one precommit and its own
`SeenCommit` entry for Y.

| Route | When A receives Y                                           | A signs | A's entry | A applies at step |
| ----: | ----------------------------------------------------------- | ------- | --------- | ----------------: |
|     0 | Full proposal before the prevote                            | Y       | Commit    |                10 |
|     1 | Full proposal during the prevote wait                       | Y       | Commit    |                10 |
|     2 | Full proposal after the nil precommit                       | Nil     | Nil       |                10 |
|     3 | Proposal header at 12 and parts at 13                       | Nil     | Nil       |                13 |
|     4 | Parts alone at 13                                           | Nil     | Nil       |                13 |
|     5 | Precommit quorum before the wait expires, parts alone at 13 | Nil     | Absent    |                13 |

On route 5 the quorum makes A sign nil. The fixture holds that vote
outside A's local vote set. FilePV records the signature even though
the saved commit omits it. The B+C signatures suffice on every route.
On routes 3–5 the [commit step](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1662-L1724)
waits for the matching block. A proposal header alone leaves A at 44.
On routes 3–6 the last input can be 1 to release A's trust poll at step 11.
If G1 is final, A stops at 44 and receives no more parts. All other
workers poll at 14. Stopped workers retain their last observation.

Whenever A applies Y it has only judged X. With anchor 68 the empty
mock builder gives X and Y the same execution block hash. With a new
G0 anchor at 69 the execution hash changes. The [ABCI fixture](alignment/recovery_quorum.rs)
checks both hashes at C. The Comet proposal hash changes in either
case, so A has no cached verdict for Y.
[FinalizeBlock](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L65-L87)
validates Y cold and submits it to the EL before changing fork choice.
B and C use cached verdicts. All three wait for `Commit` to advance
the ABCI store. The [driver](alignment/recovery_fresh.py) compares
CometBFT's saved height with a separate read of each live ABCI store.

#### Which round does A commit after signing again?

Run `alignment/recovery_fresh.py` as above and compare **`0 1 8 10 0`**
with **`0 1 8 10 2`**. Both end round zero with A locked on X. In
round one the B+C prevotes for Y release the lock. A still has X as
its last valid block and lacks Y's parts. A signs a nil precommit.

1. At step 10 B and C commit Y. A holds its own nil and C's vote for Y.
   Their combined power is 3/4, but Y has only 2/4 at A. This
   [starts a timer](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1601-L1631)
   (`mixed_wait=1`). L1 then confirms G1. Neither run polls at step 11.
2. At step 12 the timer expires. A is the proposer for round two.
   It reuses X with `POLRound=0`, processes X again and prevotes X.
   B's delayed round-one precommit then completes the quorum for Y.
   The [consensus state](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1633-L1688)
   now has `Round=2`, `CommitRound=1` and no assembled block.
3. At step 13 the first run delivers the round-one parts. A validates Y
   cold and commits it. Its saved commit has B and C for Y and A nil.
   The second run polls before the parts (`stop=2`). A stops at 44
   with its round-two prevote for X still in FilePV. All remaining
   workers poll at 14.

The [fixture](comet/testdata/recovery_fresh_test.go) controls delivery
across queues and preserves the order of local messages. For the same
cutoff and `stop=0`, compare the last FilePV signature at A with the
round that actually decides height 45.

| Route | Event before B's precommit arrives                     | A's last signature     | A's saved commit |
| ----: | ------------------------------------------------------ | ---------------------- | ---------------- |
|     6 | A signs the proposal and holds its own messages        | Round 2 proposal for X | Round 1 for Y    |
|     7 | Timeout after the proposal header and before the parts | Round 2 nil prevote    | Round 1 for Y    |
|     8 | A processes the complete proposal                      | Round 2 prevote for X  | Round 1 for Y    |

On route 7 the signed nil waits behind the queued parts. At receipt
the prevote step has already started, so A skips the second judgment
of X. The trace records `entered_two`, `prevoted_two` and `prevote_two_x`
separately. None of the three routes produces a second decision.
Stopping before the timer fires has the same prefix on all three
routes, so only route 6 includes that early stop.

The two models schedule stock timeout events and delayed messages.
They use local signers, a mock L1 and a mock EL. No finalized L1
block changes. The G1 suffix repeats the [four restart steps](#when-does-the-el-replace-the-old-suffix)
after step 11 or 14 and checks the old EL heads against the single-round
comparison. Progress assumes the scheduled events occur, including a
supplied first G1 decision. These histories give no wall-clock bound.

#### Which vote does the successor confirm?

Run `python3 alignment/recovery_confirm.py "$TLA2TOOLS_JAR" --traces`.
The [driver](alignment/recovery_confirm.py) first compares all 14
observations of the G0 prefix with the fresh proposal model. Then
the [successor model](alignment/RecoveryConfirmTrace.tla) starts at
`NewHeight`. Its four inputs are the discarded generation, the route,
the cutoff and when A's precommit for 45 reaches C. C proposes 46.

For **`1 5 2 1`**, all three saved `SeenCommit` records for 45 show
A absent. At `NewHeight` A handles its own queued nil vote. Its live
`LastCommit` now contains the signature. The [stock vote selector](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/reactor.go#L940-L953)
chooses it using the votes that C already has. The fixture controls
when the chosen vote arrives and skips the network transport.

At step 2 C [accepts the late nil](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2189-L2226).
Step 3 includes `PrepareProposal`, [block creation](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L148-L183)
and proposal signing. At step 5 C first reads the embedded commit after
reassembling the block from its own queued messages.
At step 8 all three nodes save that same commit for 45 with block 46.
At step 9 the [reopened databases](comet/testdata/recovery_confirm_test.go)
still contain each original `SeenCommit`. Block 46 has its own seen
commit and no successor yet.

| Route | A's round-one precommit | A's local entry | Never reaches C (0) | At NewHeight (1) | After Propose begins (2) |
| ----: | ----------------------- | --------------- | ------------------- | ---------------- | ------------------------ |
|     0 | Y                       | Commit          | Absent              | Commit           | Absent                   |
|     4 | Nil                     | Nil             | Absent              | Nil              | Absent                   |
|     5 | Nil                     | Absent          | Absent              | Nil              | Absent                   |
|  7, 8 | Nil                     | Nil             | Absent              | Nil              | Absent                   |

Compare **`1 4 10 1`**, **`1 7 10 1`** and **`1 8 10 1`**.
The three FilePV records differ at the end of height 45. Each successor
trace must agree, field by field apart from the route, because A's
round-one precommit is still the one available in `LastCommit`.

The last three columns show A's flag in the successor's `LastCommit`.
For `arrival=2` the vote was selected at `NewHeight` and held in transit
until after C signed the proposal.
Only the middle column on route 0 clears A's miss. A holds seat zero
in the mock parent state. [CONS-3.4-7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L112)
and [the app](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/last_commit.rs#L22-L46)
count absent and nil alike. The [ABCI fixture](alignment/recovery_confirm.rs)
supplies a recent finalized L1 anchor for the next real vote timestamps
and retains checkpoint 42. It checks the parent seat read and the
resulting header. The run ends before on-chain accounting or settlement.

#### Who signs after recovery and the first landing?

Start with **`0 1 4 128`**. A stopped at 128 on G0. B and C committed 129. The three nodes recover from 126, commit two G1 blocks and restart.
At that point they need **two different committees**. A and C sign 129.
B and C sign 130. Both pairs have three units of voting power, so the
total alone cannot tell whether the right keys signed. To confirm the
second pair's signatures we need block 131. This is also the first
height where the old G0 decision at 129 would have put A alone in charge.

Use the [Forge prerequisites](#compare-settlement-and-recovery-with-solidity)
as well as the Rust and Go dependencies for the previous comparison.

```sh
python3 alignment/recovery_rollover.py "$TLA2TOOLS_JAR" --traces
```

Read the [five rows](alignment/RecoveryRolloverTrace.tla) for that input.
`saved` and `future` are CometBFT's validator sets for H + 1 and H + 2
after committing H. `confirmed` identifies the precommits carried in H
for its parent. It says nothing about L1 settlement.

|   H | Proposer | Signs H | Saved for H + 1 | Future for H + 2 | Confirmed by H |
| --: | :------- | :------ | :-------------- | :--------------- | :------------- |
| 127 | C        | ABC     | ABC             | AC               | None           |
| 128 | A        | ABC     | AC              | BC               | ABC            |
| 129 | C        | AC      | BC              | BC               | ABC            |
| 130 | C        | BC      | BC              | BC               | AC             |
| 131 | C        | BC      | BC              | BC               | BC             |

For `signers`, `saved` and `future` read A's power plus four times B's
plus sixteen times C's. ABC is 21, AC is 33 and BC is 36. For votes
and commits read mask bits 1, 2 and 4. At 130 the stores hold a seen
commit from B and C (6). Block 131 carries that commit. The run ends
with a seen commit for 131 and no block 132 to confirm it.

**Why does 131 have to wait?** At the fixture's [unsettled limit](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L111)
of four, checkpoint 126 serves through 130. The 131 row for `0 1 4 128`
ends in `7 4 7 127 127 126`.

1. **`included = 7`.** All three L1 views include a child that records
   G1 block 127. The finalized parent still gives checkpoint 126.
2. **`blocked = 4`.** Only C calls `PrepareProposal`. The app reports
   `back_pressure` and returns no transactions without contacting the EL.
   This is an unsigned probe before round zero. No peer advances its
   signing record, stores a block or confirms 130 during this call.
3. **`matched = 7`.** The fixture advances each local finalized view
   and runs its trust worker. All three match the [EL and CometBFT hashes](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L521-L522)
   of 127 against their saved states. The driver schedules all three
   reads before the signed proposal. The protocol requires no such barrier.
4. **`checkpoint = 127`.** C now proposes with a [new anchor](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/prepare.rs#L151-L169).
   All three apps accept it. During `FinalizeBlock` the mock EL receives
   131 as head and 127 as finalized. The apps still retain 126.
5. **`floor = 127`.** After `Commit`, each app retains exactly 127–131.
   The [app](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L342-L360)
   saves 131, prunes below 127 and replies. [CometBFT](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L355-L370)
   then saves its updated consensus state. The model separates the app
   write (`SaveApp`) and cleanup (`Prune`) from the joint observation
   (`Commit`). The driver checks the endpoints of the call. The internal
   order follows the two implementations.
6. **`rechecked = 126`.** This records the checkpoint authenticated on
   the last restart, here just after 128. It stays at 126 even after the
   running app learns about 127. An uninterrupted run shows zero.

**What if the files at 126 are gone?** Compare `0 1 4 130` with
`0 1 4 131`. The former reopens before the landing. The latter reopens
after cleanup, with the original G1 genesis and no app state at 126.
After the later restart, each app starts untrusted and must read a
fresh record at 127. All three check the saved EL and CometBFT hashes.
Only the restart columns change. In both cases the same keys sign
131 and the stores agree.

The [driver](alignment/recovery_rollover.py) varies four inputs.

- `old` selects which L1 child at 69 disappears before finality, G0
  or G1. In both cases a different child carrying G1 becomes final.
- `branch` selects the [G0 history](alignment/recovery_quorum.rs).
  In 0, A holds its round-zero lock and all three halt at 128. In 1,
  A has prevoted again in round two while only B and C have committed
  the round-one decision. In 2, A gets the missing parts and commits
  it too. The driver matches every earlier observation through the
  local checkpoint check against the round or fresh proposal model.
  Label 42 there means the common checkpoint at 126 here. The new
  comparison replaces the two supplied G1 decision and commit rows.
- `mode` controls the seats in the [staking test](alignment/RolloverTrace.t.sol).
  Mode 0 keeps fallback, 1 selects BC, 2 selects AC, 3 first selects
  BC at 128 and 4 selects AC at 127 followed by BC at 128.
- `cut` is 0 for continuous execution, 126 for a restart after
  InitChain or 127 through 131 for a restart after that commit.
  Each cut reopens the three apps, the CometBFT databases and FilePV.

**Why use these heights?** The contract freezes the seats at block
start. The [generation and epoch rules](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L185)
require full stores on consecutive blocks here. Forge starts from
the same contract state at 126 on both branches. On G1 it copies the
seats at 127, then the fixture requests A's exit and restores B in
mode 4. The next full store at 128 sees that change. Blocks 129 through
131 update the snapshot height while retaining the records from 128.
Each full store first affects [who signs two blocks later](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L194-L199).

Each G1 pair has exactly the anchored minimum of 3,000,000,002 base
units. The two extra units count toward the minimum even though they
add no voting power. G0 at 129 is one unit below its own threshold.
An old node that committed 129 has queued A alone for 131. A node
still at 128 has queued powers 1, 1 and 2 for 130. Neither update
belongs to the new generation.

**What crosses the boundary?** The [Rust fixture](alignment/recovery_rollover.rs)
checks the published genesis against the retained copy and checks
that there is no separate trust root. The [Go fixture](comet/testdata/recovery_rollover_test.go)
reads each publication, checks the [generation start](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L511-L515)
and uses stock CometBFT v0.40.1 with a separate FilePV per generation.
The first proposal has an empty LastBlockID and LastCommit. Its anchor
provides the actual stake threshold. The synthetic parent holds the
maximum uint256 until then. Both initial heights use the recovery keys.

The fixture pauses one recipient with exactly two thirds of the power
at each vote step. That recipient has no lock after the partial prevote
and no decision after the partial precommit. After full delivery it
checks the lock on all three nodes, then verifies their commits. Rust
checks that forkchoice installs the new head before the app reads its
snapshot. It compares the resulting validator updates with both CometBFT
sets and checks that the closed G0 files remain byte-for-byte identical.

**Limits.** The G0 CometBFT state at 128 is a fixture. G1 starts from
the checked InitChain result. The test drives round zero with all
eligible keys present. It schedules messages within CometBFT and calls
the apps over local ABCI sockets.
Mock L1 supplies the recovery record, a later finalized header and
its child with the new landing. The fixture links that child to its
parent and schedules finality. It skips the intervening L1 blocks and
does not run an Inbox settlement or a prover. The mock EL serves Forge's 258
snapshot words at each selected hash. It does not execute the staking
transactions in those payloads or prove their state roots. A cut is a
coordinated clean reopen. All paths finish by reopening the CometBFT
stores and reading the app files. The comparison assumes successful
writes and pruning. The launcher, full network reactor,
crash replay, remote signers and time to recovery are outside this comparison.

#### Who has to wait for L1 at 131?

Keep the [G1 history through 130](#who-signs-after-recovery-and-the-first-landing)
with B and C at 129 on G0 and no restart. Run the same toolchains with

```sh
python3 alignment/recovery_finality.py "$TLA2TOOLS_JAR" --traces
```

Start with input **`4 4 0`**. The first 4 selects the change from AC to
BC. The second 4 is a bit mask. Only C's own L1 reports the landing of
127 as final. The zero defers polling the new record. All three apps
already trust 126 and have seen the new landing included.

| Round | Proposer | Accepts | Prevotes for the block | Nil prevotes | Precommits for the block | Result                                           |
| ----: | :------- | :------ | :--------------------- | :----------- | :----------------------- | :----------------------------------------------- |
|     0 | C        | C       | C                      | B            | None                     | After the prevote timeout B and C precommit nil. |
|     1 | C        | B and C | B and C                | None         | B and C                  | B and C commit before A finishes.                |

C has two of three units of power. An exact two thirds does not lock
the block. After the nil precommits the fixture lets the missing
validators see finality and expires the precommit timer. CometBFT's
priority update selects C again in this example. A is outside the
committee and its L1 still lags.

**What can A have saved while it waits?** A rejects the proposal in
[`ProcessProposal`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L48-L80).
It receives the votes, locks the complete block and learns the decision.
The [Go test](comet/testdata/recovery_finality_test.go) reads all three
stores as each peer starts `FinalizeBlock`. [CometBFT saves the block](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1767-L1818)
before calling the app. The [Rust test](alignment/recovery_finality.rs)
then pauses A's actual [anchor confirmation](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L433-L461)
on a pending poll. The observation at A is split across these stores.

| During A's wait      | A                                                       | B and C         |
| :------------------- | :------------------------------------------------------ | :-------------- |
| Block store          | Block 131, seen commit for 131 and block commit for 130 | Same            |
| Comet state          | 130                                                     | 131             |
| Committed ABCI files | 126 through 130                                         | 127 through 131 |

The fixture checks that A made no EL call during the wait, then advances
only A's L1. The same future checks the header and executes the block.
The round ends with all three apps at 131. In the exported row,
`hot=6` marks the two cached verdicts. `cold=waited=1` identifies A.
`ahead=6` records the apps already at 131 when A waited.
`seen=confirmed=6` represents two different heights.

Change the input to **`4 2 0`** to make C itself lag. The signed
proposal is an empty placeholder. All three apps reject it and both
validators prevote nil. Use **`4 4 1`** to poll the matching 127 record
as each view advances before a proposal. `matched` and `trusted` are the
masks for **127** before voting and at the end of the round. A zero bit
can still mean the app trusts 126. The last sample follows a record
check on any peer that still needs it.

The [model](alignment/RecoveryFinalityTrace.tla) assumes all votes and
block parts arrive, timers fire when scheduled, and local finality
catches up as described. The driver schedules polls explicitly. It
measures neither autonomous poll timing nor the time needed for a quorum.

#### Does the handshake execute 131 again?

Keep [the same parent at 130](#who-has-to-wait-for-l1-at-131).
Start with the cases where all three nodes see the finalized landing
of 127 before round zero.
Two apply the decision. Interrupt only the third node, reopen its stores,
run the stock CometBFT handshake and let all three sign or observe 132.

```sh
python3 alignment/recovery_store.py "$TLA2TOOLS_JAR" --traces
```

Compare **`4 1 2 0 0`** and **`4 1 3 0 0`**. Mode 4 changes the signing
set from AC at 129 to BC at 130. Target 1 selects A, whose last
signature stays at 129. The third number selects the interruption.
The last two zeros keep the L1 tip fixed during the handshake. In
both runs Comet has saved block 131 and its `FinalizeBlock` response. The
live app reports height 130. After reopening, `Info` reports 130 in the
first case and 131 in the second. That difference changes the [handshake](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L404-L451).

| Stop | Last completed operation on the target          | Comet state | Last app file | Handshake        |
| ---: | :---------------------------------------------- | ----------: | ------------: | :--------------- |
|    0 | Save the block and commits                      |         130 |           130 | Call the app     |
|    1 | Finish `FinalizeBlock` in the app               |         130 |           130 | Call the app     |
|    2 | Save the response in Comet                      |         130 |           130 | Call the app     |
|    3 | Save the pending app state before pruning       |         130 |           131 | Use the response |
|    4 | Complete `Commit` in the app but lose the reply |         130 |           131 | Use the response |
|    5 | Deliver the reply to Comet                      |         130 |           131 | Use the response |
|    6 | Save the new Comet state                        |         131 |           131 | No replay        |

Read the four [observations](alignment/recovery_store.py) per input
in order. Step 0 samples the interruption. Step 1 reads the reopened app
after a fresh check of checkpoint 127 in these two runs. Step 2 samples the handshake result.
Step 3 follows the finalized landing of 128 and the decision at 132.
`replay` counts Comet blocks replayed. `finals` and `commits` count calls
that completed in the actual app. `ack` counts Commit replies that reached
the executor. A replay can have all three call and reply counts at zero.

The [Go fixture](comet/testdata/recovery_store_test.go) interrupts the
[executor](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L325-L370)
and checks stored responses, state, votes and signatures against another
node. The [Rust fixture](alignment/recovery_store.rs) compares the pending
state and ABCI response across peers and through a real app replay. At
stops 1 and 2 the mock execution engine has already reached 131 when
the app reloads 130. Stop 3 constructs the image between [the save and
prune calls](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L345-L360)
using `Store::save` on the actual pending state. File 126 survives the
handshake. When the retained floor advances again at 132, the app removes
126 and 127. The successor also confirms the exact votes seen for 131.
The commit for 132 itself still lacks a successor.

The [model](alignment/RecoveryStoreTrace.tla) separates the app file,
live state, execution head and each Comet store. It assumes a successful
reopen, eventual L1 and EL responses, and delivery of all eligible votes.
The test controls call boundaries and reopens local stores cleanly.
It does not simulate power loss, partial file writes, WAL replay
or a launcher restart.

#### Can a new L1 head release a replay?

Compare **`4 1 0 1 0`** and **`4 1 0 2 0`** from the same command.
B and C have committed 131. A is an observer and its own L1 still
reports the parent as final. It rejects the proposal locally, receives
the decision and stops after saving the block. The replacement at the
same L1 height affects only an unfinalized child.

| A's view                                                       | Latest checkpoint | Locally finalized checkpoint | App height |
| :------------------------------------------------------------- | ----------------: | ---------------------------: | ---------: |
| Child 1 lacks the landing                                      |               126 |                          126 |        130 |
| Alternative start with child 2, same root and a different hash |               127 |                          126 |        130 |
| Either start after switching to the selected child             |               127 |                          126 |        130 |
| The selected child becomes final and the handshake finishes    |               127 |                          127 |        131 |

The fourth input selects the starting child. The [app fixture](alignment/recovery_store.rs)
reads the sibling's header and verifies the Inbox witness. Both paths
restart on that sibling. They keep the same `FinalizeBlock` request
pending across two [local anchor reads](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L433-L459).
After the first read the fixture replaces the child. After the second it
reports the new child as final. Both times the app file and execution
head still identify 130. These two waits are scheduled by the test.
They give no bound on the number of retries in a running node.

In the trace, `tip` identifies the observed child and `latest` gives its
checkpoint. `finalized` is the local finalized L1 height relative to the
common parent. `polls` counts the waits in this replay. `accepted` records
acceptance of a live proposal and is zero on steps without a proposal.
At step 2 the replay has adopted checkpoint 127 while the worker's
last matched record is still 126. The fixture refreshes the worker at
127 before advancing to 128. At step 3, block 132 confirms 131.

#### Which checkpoint does replay pass to the execution engine?

Keep **`4 1 0 2`** fixed and vary the last input, `advance`. A starts
with an unfinalized sibling that has the same Inbox root as the selected
child. The validators decide 131 with an anchor for checkpoint 127.
Change when A sees the next landing, 128. Read step 2 after the
[handshake](comet/testdata/recovery_store_test.go).

| Advance | What A sees                                      | Latest checkpoint | Worker target | Matched | Safe | Finalized |
| ------: | ------------------------------------------------ | ----------------: | ------------: | ------: | ---: | --------: |
|       0 | Only 127 becomes final during the wait           |               127 |           126 |     126 |  131 |       127 |
|       1 | Both landings become final during the wait       |               128 |           126 |     126 |  131 |       127 |
|       2 | Both are final at the first worker poll          |               128 |           128 |     128 |  131 |       127 |
|       3 | Same timing as 2, but the record read fails once |               128 |           128 |       0 |    0 |       127 |

In 1 the [worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L185)
last checked 126 before replay. Its next poll goes directly to 128.
In 2 it has already checked both hashes for 128. In 3 it knows the
target and lacks the Comet hash. The ABCI app can still replay 131.
It checks the historical L1 header from the decision and sends the
[execution engine](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L367-L428)
a zero safe hash. The finalized hash comes from the anchor for 127.
The retry reads the missing record at the same L1 block before 132.

In the [trace](alignment/recovery_store.py), `known` names the target
and `trust` is zero until the worker matches it. `safe` and `settled`
give the heights of the safe and finalized hashes in this step's
`FinalizeBlock` forkchoice request. The [fixture](alignment/recovery_store.rs)
maps the observed hashes back to the mock EL chain. Both fields are zero
when `finals=0`. All four cases end with a safe hash for 132 and a
finalized hash for 128. The test observes the requests to the mock EL.
It does not check how a production engine processes them.

#### What does a zero safe hash do to the RPC tags?

The execution client keeps its previous safe block. Check the effect
separately with the [execution comparison](alignment/recovery_engine.py).
Use the [local devnet setup](#repeat-the-checkpoint-sequence-on-a-local-devnet)
with `LANDER_ANVIL_IMAGE` and `ALETHIA_RETH_IMAGE` from the selected client.

```sh
python3 alignment/recovery_engine.py "$TLA2TOOLS_JAR" --traces
```

Map checkpoint 126 to genesis and subtract 126 from the other store
heights. The first four inputs describe the calls. They say whether the
proposal passed, whether the app sent forkchoice before the stop,
whether replay calls the real app and whether its landing record is
missing. The 137 histories have four distinct sequences of explicit
forkchoice requests. Adding payload submission separates a fifth case.

The fifth input selects when to restart the target execution client.
Use zero to keep it running. Compare **`1 0 1 0 0`** to **`0 0 1 0 0`**.
In the first case,
[`ProcessProposal`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L106-L124)
submits the payload at 5 before the interruption. The second rejects
the proposal before submission. Both leave the head at 4. At replay
both submit 5 and send a forkchoice request for it. In **`0 0 1 1 0`**,
the landing record is still missing at replay.

| Boundary  | Payload | Tags before explicit forkchoice | Request (head, safe, finalized) | Latest | Safe | Finalized |
| --------- | ------: | ------------------------------- | ------------------------------- | -----: | ---: | --------: |
| Stop      |    None | 4, 4, 0                         | None                            |      4 |    4 |         0 |
| Reopen    |    None | 4, 4, 0                         | None                            |      4 |    4 |         0 |
| Replay    |       5 | 4, 4, 0                         | 5, unknown, 1                   |      5 |    4 |         1 |
| Successor |       6 | 5, 4, 1                         | 6, 6, 2                         |      6 |    6 |         2 |

In the [model](alignment/RecoveryEngineTrace.tla) an all-zero request
means no explicit forkchoice update. In the replay row only the safe
hash is zero. The earlier
finalized tag at height zero identifies the actual genesis hash.
[Reth checks finality first](https://github.com/paradigmxyz/reth/blob/749867fecaafa39bdc1b176976df0cee2c8f8f37/crates/engine/tree/src/tree/forkchoice.rs#L480-L496)
and [leaves safe alone](https://github.com/paradigmxyz/reth/blob/749867fecaafa39bdc1b176976df0cee2c8f8f37/crates/engine/tree/src/tree/forkchoice.rs#L440-L459)
when the caller supplies the unknown hash. With **`1 1 1 0 0`** the same
block goes through payload processing and forkchoice twice. Its tags
stay at 5, 5 and 1 through replay.

The [fixture](alignment/recovery_engine.rs) builds a fresh G0 chain
with four validators, depth four and two test-verifier landings on
Anvil. It checks six decisions against the source EL. Blocks 1–5 have
successor confirmation. For 6 the fixture reads the local commit.
It checks the anchor witnesses for 5 and 6, stops the producer and
starts a fresh Alethia Reth per sequence. Each tag must identify the
same hash on the source chain and the target's canonical chain.

Each row samples the tags after any payload submission and again after
any explicit forkchoice update.
[Building a payload](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/engine/rpc_engine.rs#L124-L152)
also sends a parent forkchoice with attributes. The fixture executes
that call inside `new_payload`. It samples after the method returns.

#### Which states survive a restart of the execution client?

Keep the first four inputs and set the last to `1` or `3`. The fixture
restarts the same container once, before step 1 (reopen) or step 3
(successor). It checks the container ID and changed start time. Before
sending another payload it reads the three tags again, checks canonical
headers at 4 and 5 and queries historical state for each one present.
The `held` mask gives 4 one bit and 5 the next. Zero in all four
restart fields means no restart at this step.

| Inputs      | Restored latest, safe, finalized | Held | Next operation                  |
| ----------- | -------------------------------- | ---: | ------------------------------- |
| `1 0 1 0 1` | 4, 4, 0                          |    1 | Submit 5 again, then select it. |
| `1 1 1 0 1` | 5, 5, 1                          |    3 | Repeat both calls for 5.        |
| `0 0 1 1 3` | 5, 4, 1                          |    3 | Submit 6 and select it.         |

In the second example the corresponding ABCI file is still at 130,
even though the EL has already selected 131. The
[startup search](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L90-L112)
needs the block and its state. The comparison checks that the EL holds
the height of the last app file in every corresponding store history.
It also checks that all later calls and tags match the uninterrupted run
through block 6. A payload seen before a restart need not be canonical.
The test makes no claim about the cache of such payloads.

The shorter chain reproduces the calls from proposal validation and
finalization with different blocks. The ABCI restart and the EL restart
run separately. The test does not run proposal construction on the
target, recreate the G1 fork, interrupt a disk write or prove the landings.

#### Where does replay start when the app and EL disagree?

Read the [startup search](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L50-L112)
alongside `Open` in the [joint model](alignment/RecoveryJointTrace.tla).
The app needs a saved file **and** the matching canonical execution block
with its state. It selects the highest such height. For overlapping
contiguous histories, this is the lower of the two heads. If they
do not overlap, the app asks its EL to sync to the newest saved block
and searches again. Read `Info` **before** CometBFT starts to see which
height the app actually chose.

Run the [comparison](alignment/recovery_joint.py) with the
[local devnet setup](#repeat-the-checkpoint-sequence-on-a-local-devnet),
`LANDER_ANVIL_IMAGE`, `ALETHIA_RETH_IMAGE` and the
[offline Solidity build](#compare-settlement-and-recovery-with-solidity).

```sh
python3 alignment/recovery_joint.py "$TLA2TOOLS_JAR" --traces
```

The [bootstrap](alignment/recovery_bootstrap.rs) starts four validators
with equal voting power and a limit of four unsettled blocks. A real
lander batch settles G0 block 1. The fixture stops consensus at 5,
calls `recover` on the deployed Inbox and waits for Anvil to finalize
the receipt. It checks the retained landing and the new generation.
G1 starts with new Comet and app directories, the same validator keys
in a new signing domain, and the same four ELs. The old signing files
remain untouched. All four ELs keep block 1 and replace blocks 2–5.
The model starts at this boundary. Each new landing then allows one
more block.

The [fixture](alignment/recovery_joint.rs) stops all four validators
at heights 6, 7 and 8. Each input triple follows **one peer across all
three stops**. Its first two entries count the newest app files moved
aside while the processes are stopped. The last entry is the EL lag
at 8. The two lagging peers receive fresh isolated Reth instances.
The test submits the original G0 block 1 and only the selected G1
prefix to each. It leaves every app file at 8 in place. A second
network repeats the three stops with one change. The EL on the third
row below starts one block further behind. The table uses the order
from the TLC inputs. The native run reverses the assignments.

| Input              | `Info` at 6 | `Info` at 7 | `Info` at 8 |
| ------------------ | ----------: | ----------: | ----------: |
| `0 4 0`            |           6 |           3 |           8 |
| `1 0 1`            |           5 |           7 |           7 |
| `2 1 4` or `2 1 5` |           4 |           6 |      4 or 8 |
| `4 3 0`            |           2 |           4 |           8 |

Follow **`2 1 4`**. Steps 8–11 cover the third interruption.

1. Before stopping, both heads are 8. The landing is 4. The `files`
   and `held` masks are both 31. The low bit represents the landing,
   followed by the next four heights.
2. The test restarts each selected EL and checks that its container
   ID stayed the same and its start time changed. Before opening the app,
   this peer has all five files but only block 4 in the execution window.
   Its tags are `4 4 1` and `held` is 1.
3. Before starting Comet, query the live ABCI socket. The
   [Info reply](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L16-L47)
   matches the saved height and hash of 4. The newest file is still 8.
4. Start Comet over the retained stores, WAL and signing state.
   [Handshake replay](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L459-L518)
   restores the execution head to 8. The tags are now `8 8 4`. The `held`
   mask returns to 31 while `files` stays at 31. The app trusts the
   landing at 4.

Now follow **`2 1 5`**. The oldest retained file is still 4. The EL
starts at 3, so `held` is zero. The [observer](alignment/recovery_peer.rs)
waits for two missing-block retries from this app at the same height.
It checks that the ABCI port refuses a connection after each one,
then connects the EL to one local peer. Only the `Info` row records
the observed retry target in `waited`. A zero elsewhere means no
target was recorded for that row.

| Observation         | Latest, safe, finalized | Held mask | Retry target | ABCI reply | App trust |
| ------------------- | ----------------------- | --------: | -----------: | ---------: | --------: |
| After EL restart    | 3, 3, 1                 |         0 |            — |          — |         — |
| Before Comet starts | 8, 3, 1                 |        31 |            8 |          8 |         — |
| After handshake     | 8, 3, 1                 |        31 |            — |          — |         4 |
| After block 9       | 9, 9, 5                 |        31 |            — |          — |         5 |

Here the EL caught up to 8 before the app opened. The handshake had
no blocks left to replay. The [startup call](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/mod.rs#L434-L444)
specifies only the head and sends zero for both other hashes.
The tag values come from RPC reads. This run does not capture Engine
API request bodies.
[SYNC-9-3 and SYNC-9-15](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L521-L524)
describe two different checks. `FinalizeBlock` passes the proven
checkpoint to forkchoice. Public services must read app trust.
Inferring that trust from the EL's finalized tag would give the wrong
answer at the third observation.

Steps 12 and 13 let all four peers reach 9 and 10. On live rows,
`confirmed` identifies the preceding block whose commit appears in the
successor. It is zero while Comet is stopped. The driver prints the
actual voters for 7, 8 and 9 separately. These are
the first new blocks after each stop. Bit zero identifies the first
listed peer. The commit needs strictly more than two thirds of the
voting power. The signer set can vary. It is checked across peers
within a run and excluded from the deterministic row comparison.

TLC can interleave individual replay steps. The implementation checks
the boundaries above, including the contents of every retained file
and canonical hashes. It does not observe the order of internal calls
across peers. The model treats delivery of the whole prefix as one
step. It does not predict when a peer will become available, or which
file would win if the app saw a partially synced prefix. All three
stops are coordinated. The test uses a statement verifier fixture and
a single local L1 history. It does not simulate a torn write or an L1 reorg.

#### Who signed while A was catching up?

Keep three validators running while A restarts with files 4–8 and an
EL at 3. The [fixture](alignment/recovery_catchup.rs) uses the same G1
bootstrap as above. Run the [comparison](alignment/recovery_catchup.py)
with the same prerequisites.

```sh
python3 alignment/recovery_catchup.py "$TLA2TOOLS_JAR" --traces
```

The only input, `release`, is the L1 checkpoint at which A's EL may
connect to its peer. Follow `release = 6` through
[the model](alignment/RecoveryCatchupTrace.tla). The last column
starts at the first block decided in A's absence, once its successor
is available.

| Step | Network tip | Landing | A's file and its checkpoint | A's EL tags | A's trusted height | A's Comet height | Confirmed voters |
| ---: | ----------: | ------: | --------------------------- | ----------- | -----------------: | ---------------: | ---------------- |
|    0 |           8 |       4 | 8, 4                        | 8, 8, 4     |                  4 |                8 | —                |
|    1 |           8 |       4 | 8, 4                        | 3, 3, 1     |                  — |                — | —                |
|    2 |           9 |       5 | 8, 4                        | 3, 3, 1     |                  — |                — | —                |
|    3 |          10 |       6 | 8, 4                        | 3, 3, 1     |                  — |                — | 9 by BCD         |
|    4 |          10 |       6 | 8, 4                        | 8, 3, 1     |                  6 |                — | 9 by BCD         |
|    5 |          10 |       6 | 10, 6                       | 10, 10, 6   |                  6 |               10 | 9 by BCD         |
|    6 |          11 |       7 | 11, 7                       | 11, 11, 7   |                  7 |               11 | 10 by BCD        |
|    7 |          12 |       8 | 12, 8                       | 12, 12, 8   |                  8 |               12 | 11 by ACD        |

1. **Steps 1–3.** Two startup retries identify block 8 as the missing
   target. The waiting rows carry that same observation in `waited`.
   After advancing L1, the fixture checks the port again before peering.
2. **Step 4.** Read `Info` and wait for a ready
   [`/status` reply](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L151-L159)
   directly from the ABCI port. The saved head is 8. Its anchor still
   names 4, but the saved history already contains both
   [hashes for 6](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L147-L187).
   The test reads the EL tags after that reply and starts CometBFT last.
3. **Steps 5–7.** A catches up from the network. Stop B only after A
   reaches 10. With four equal votes the three remaining validators
   must all sign to commit. `Decide` records the voters at each height.
   `Sample` reads the preceding set, just as the
   [commit check](alignment/recovery_bootstrap.rs) reads the successor.
   Bits 0–3 identify A, B, C and D. Mask 14 at step 6 still refers to
   block 10. Only mask 13 at step 7 demonstrates A's vote for 11.

With `release = 5`, A trusts 5 before Comet starts and needs one block
to catch up. The commit in 11 then demonstrates A's vote for 10.
On later landings, `Poll` can run before the decision, between that
decision and its application, or after application. The live sample
waits for the refresh.

#### When can A restart with its validator key?

Try the other two release points in the same command. In both runs
A has files 4–8, its saved anchor names checkpoint 4, and the EL has
just reached 8. ABCI `Info` gives the same answer in both runs.
The [trust check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L147-L187)
also needs the execution and CometBFT hashes at the target.

| Release | Tip | Target before Comet starts | App status  | Launch order             | First vote required from A | Confirmed in |
| ------: | --: | -------------------------: | ----------- | ------------------------ | -------------------------: | -----------: |
|       8 |  12 |                          8 | Ready       | Validator                |                         13 |           14 |
|       9 |  13 |                          9 | Catching up | Follower, then validator |                         14 |           15 |

Follow three separate observations through the second row.

1. **Before Comet starts**, `target = 9` and `trusted = 0`. Zero here
   means the app has yet to match its target. The fixture checks the
   target against the landing and a continuously running peer, including
   the commit carried in block 10. A's own history ends one block short.
2. **During launch**, the [launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L134-L176)
   can start CometBFT without the key. In the model `Match` requires
   both the saved block and EL state. A later `Promote` enables voting.
   The fixture reads only new log lines and checks the order of the
   follower, restart and validator messages. The `route` column is 2
   for that sequence, 1 for direct admission and 0 outside that sample.
3. **After rejoining**, check the validator address over Comet RPC, then
   stop B. The successor of 14 confirms that A signed. These runs keep
   the original Comet stores and signing state. They exercise the trust
   condition of [SYNC-9-10](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L521-L524)
   with the same signer throughout.

**Why can two runs of 9 give different safe tags?** At each
[forkchoice update](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L374-L427)
the app supplies a zero safe hash until it trusts the chain. The pinned
Reth versions retain the previous safe tag on that request. A trust
refresh by itself sends no update. The model lets the first successful
match occur after any block from 9 through 13.

| Match occurs       | Latest, safe, finalized at 13 | At 14      |
| ------------------ | ----------------------------- | ---------- |
| Before applying 13 | 13, 13, 9                     | 14, 14, 10 |
| After applying 13  | 13, 3, 9                      | 14, 14, 10 |

The [driver](alignment/recovery_catchup.py) requires both histories
in the TLC export. They may differ only in that one observation of
`safe`. Each network run supplies its own actual tag. As a separate
control, the [fixture](alignment/recovery_catchup.rs) feeds the same
blocks to two fresh ELs and changes the safe hash input after block 9
or after block 13. It checks every tag by hash through 14. These calls
test both EL outcomes without controlling the live trust worker.
The network samples do not establish the precise refresh height.

#### Who signs block 13 after an L1 reorg?

Keep the same four validators and the bound `U = 4`. Stop A at block 8
with its own EL at 8. Let B, C and D reach 12, then reopen A's app
while its CometBFT process is still stopped. Run the
[comparison](alignment/recovery_return.py) with the prerequisites above.

```sh
python3 alignment/recovery_return.py "$TLA2TOOLS_JAR" --traces
```

Number L1 blocks from the finalized block at the first observation.
This Anvil fixture puts `finalized` two blocks behind `latest`.
Both histories land checkpoint 9 in L1 block X at offset 3. With
`replace = 1`, replace X with an empty sibling Y before finality.
Check that the original receipt disappears and the latest Inbox
returns to 8. Resubmit the same batch at offset 4. With `replace = 0`,
keep X and mine an empty block at 4.

Now pause at latest offset 5. Both latest Inbox reads give 9. Which
checkpoint does A need to match against its local history? Read
[SYNC-9-4 and SYNC-9-5](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522)
and follow `Refresh` and `Launch` in the
[model](alignment/RecoveryReturnTrace.tla).

| Finalized block at offset 3 | Checkpoint there | Tip before launch | A's first process | When block 13 is decided                 |
| --------------------------- | ---------------: | ----------------: | ----------------- | ---------------------------------------- |
| X                           |                9 |                13 | Follower          | Before A starts CometBFT                 |
| Y                           |                8 |                12 | Validator         | After B stops and offset 4 becomes final |

Wait for A to catch up and run with its key before stopping B. In the
run with X the launcher restarts the follower with the key once the app
matches 9. With Y, A already matches 8 at launch. Finalizing
offset 4 brings both runs to checkpoint 9. Land checkpoint 10 and
wait for block 14. Its commit for 13 identifies the earlier voters
even though A, C and D are now online in both runs.

Read the 17 [columns](alignment/recovery_return.py) in four groups.

- `replace step latest finalized first receipt` describe the input,
  observation number and L1 offsets. `first` is 0 before X, 1 for X or
  2 for Y. `receipt` is 0 when the landing of 9 has no canonical receipt.
- `pending checkpoint tip` are the latest and finalized Inbox heights
  and the L2 tip. Here `pending` names a mined value at `latest`.
- `app anchor target trusted comet route` track A. Its file can still
  name checkpoint 4 while its trust worker sees 8 or 9. Zero marks an
  unmatched target in `trusted` or a stopped process in `comet`.
  At the first joined sample, `route` counts launches, one with the key
  or two starting with a follower. It is zero at all other samples.
- `confirmed voters` identify the previous height and its signer mask.
  A, B, C and D contribute bits 1, 2, 4 and 8. Look for `13 14` with X
  and `13 13` with Y.

The [fixture](alignment/recovery_return.rs) follows the parent hashes
from the initial finalized block, checks the receipt against that
chain and reads the finalized Inbox by canonical block hash. It matches
both L2 hashes at the app's exact L1 target. The launcher log records
how A started. Only the successor commit demonstrates who voted.
The fixture chooses when to resubmit and when to launch. No finalized
L1 block or committed L2 block is replaced in either history.

One timing detail is invisible in the rows. Replacing X leaves the
finalized block at offset 1 unchanged, so A can reuse its last read.
Later the fixture waits at finalized offsets 4 and 8. The worker can
skip any of 5, 6 and 7, which all show checkpoint 9. The
[rule checks](alignment/sensitivity.py) make the worker miss checkpoint
10 only if it jumps from 4 to 8, then in a separate check only if it
jumps from 6 to 8. Each must violate `ReturnOrder`. A model that forces
a poll at every block would miss both changes.

#### Can A precommit before it can apply the block?

Yes. Start all four G1 validators at block 8 with an unsettled limit of
four. The Inbox checkpoint is 4. Use the same prerequisites as the
[return test](#who-signs-block-13-after-an-l1-reorg).

```sh
python3 alignment/recovery_views.py "$TLA2TOOLS_JAR" --traces
```

Read the [model](alignment/RecoveryViewsTrace.tla) beside the
[network fixture](alignment/recovery_views.rs). Choose whether A alone
or both A and B initially lag, whether A sees 5 on the way to 6 and
whether A restarts with a saved decision.
Only the local [finalized tag](alignment/recovery_view_rpc.rs) is held
back. Each reply comes from a numbered block already observed as final
on the same Anvil chain. Read each checkpoint by its canonical L1 hash.

Check the L1 clock before interpreting a wait. Anvil can give blocks
mined together the same timestamp. The [app](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L494-L521)
requires at least one second per height above the local finalized header.
The [fixture](alignment/recovery_return.rs) sets a one-second interval
and mines two successors before taking the first pin. It checks parent
hashes and increasing timestamps back to that pin. On replacement it
also checks the original block while it is still canonical.

| Observation                 | Finalized checkpoint at A / B / C / D | Network tip | A's Comet store | A's app | A's latest / safe / finalized |
| --------------------------- | ------------------------------------- | ----------: | --------------: | ------: | ----------------------------- |
| Start                       | 4 / 4 / 4 / 4                         |           8 |               8 |       8 | 8 / 8 / 4                     |
| A and B lag, if selected    | 4 / 4 / 5 / 5                         |           8 |               8 |       8 | 8 / 8 / 4                     |
| Only A lags                 | 4 / 5 / 5 / 5                         |           9 |               9 |       8 | 8 / 8 / 4                     |
| A still waits               | 4 / 6 / 6 / 6                         |          10 |               9 |       8 | 8 / 8 / 4                     |
| Reopen A's app, if selected | 4 / 6 / 6 / 6                         |          10 |               9 |       8 | 8 / 8 / 4                     |
| Replay on A, if selected    | 4 / 6 / 6 / 6                         |          10 |               9 |       8 | 8 / 8 / 4                     |
| A reads 5, if selected      | 5 / 6 / 6 / 6                         |          10 |              10 |       9 | 9 / 9 / 5                     |
| A reads 6                   | 6 / 6 / 6 / 6                         |          10 |              10 |      10 | 10 / 10 / 6                   |
| B is offline                | 7 / off / 7 / 7                       |          11 |              11 |      11 | 11 / 11 / 7                   |
| Confirm the new quorum      | 8 / off / 8 / 8                       |          12 |              12 |      12 | 12 / 12 / 8                   |

Pause at the third row. Three separate checks explain the numbers.

1. [Proposal processing](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L153-L175)
   rejects an anchor that A cannot yet confirm. CometBFT can
   [prevote nil](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1407-L1434)
   and later [precommit a proposal it has](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1558-L1576)
   after more than two thirds prevote for it. B, C and D suffice.
2. CometBFT [stores its decision](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1766-L1806)
   before applying the block. Without a cached verdict, the app
   [checks the anchor again](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L429-L463).
   The fixture reads A's actual block store, waits for two more header
   probes, then compares its durable files and Reth tags to the
   corresponding window saved on C. A's app can stay one behind its
   own Comet store and two behind the network.
3. At tip 8, a finalized checkpoint of 5 allows the next block.
   If A and B both still see 4, they are at their own limits.
   The [observer](alignment/recovery_views.rs) sets `stalled` from
   those heights and checks all four consensus processes are at 9.
   Read their rounds after C and D see 5 and again before releasing B. The split must
   occur strictly after the largest initial round and before the
   smallest final round. C and D prevote for the same
   [block ID](https://github.com/cometbft/cometbft/blob/v0.40.1/types/block.go#L1473-L1494),
   including the part count and part set hash. A and B both sign nil.
   A timeout fails the run. The
   [WAL reader](alignment/testdata/view_votes.go) verifies local votes
   only after stopping each node. A missing record cannot stand in for
   a signed nil. A vote can enter the internal queue before the height
   ends and reach the WAL after the end marker. The reader checks
   the signature and the marker for the preceding height in both cases.

The two extra rows split the restart into observable steps. Stop A's
Comet process abruptly, stop its app and retain the execution client.
The last WAL end marker is 9. Reopen only the app and ask for ABCI
`Info`. The height and hash still identify block 8. In this row
`phase = 1` and `info = 8`. All other rows have `info = 0`.

Now start Comet. Its [handshaker](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L402-L451)
sees app height 8, block store height 9 and consensus state height 8.
The [log check](alignment/recovery_view_replay.rs) requires a replay
using the real app. At `phase = 2` the handshake is still waiting
after repeated L1 reads. The WAL prefix and signing state must remain
intact. The two restart rows use the WAL end height in the store
column while Comet RPC is unavailable. After release the handshake
must finish with the hash of block 9, even if A sees 6 immediately.
Ordinary live observations use `phase = 0`.

The [driver](alignment/recovery_views.py) prints six values per
decision. They give the round, block prevotes, nil prevotes, block
precommits, the signers C saw at the tip and the signers the next
block carried. Masks assign A, B, C and D bits 1, 2, 4 and 8. In one
restart run, block 9 gave `(2, 14, 1, 15, 7, 15)`. A prevoted nil. C initially
saw A, B and C precommit. Block 10 carried all four signatures.
Other runs can have different rounds or signer sets.

TLC checks the 20 columns from `laggers` through `info` at the
boundaries above. `confirmed` and `voters` report C's decision at 10
or 11 only once the successor confirms its round and block ID.
The [commit comparison](alignment/recovery_view_votes.rs) checks
both signer sets against the signed WAL records separately. The model
abstracts away individual votes at 9 and the timing of message delivery.

#### What if the first landing disappears while A is waiting?

Keep A on checkpoint 4. C and D have seen checkpoint 5. Can a
transaction landing checkpoint 6 change who decides block 9 before
that transaction is final?

```sh
python3 alignment/recovery_branch.py "$TLA2TOOLS_JAR" --traces
```

First let B see checkpoint 5 too. B, C and D decide 9. A stores 9
while its app is still at 8. Now repeat with B still at checkpoint 4.
C and D alone cannot decide 9. There are enough decided blocks to
prepare the same one-block batch ending at 6 in both runs.

The [fixture](alignment/recovery_return.rs) numbers the first finalized
L1 block zero. The latest block is two ahead. At offset 3 land
checkpoint 6 in X. Either keep X or replace it with an empty sibling
Y before finality and resubmit at offset 4. The table follows Y.
Read each row from left to right. The last two columns compare the
height on C in different runs of the same L1 schedule.

| Latest / finalized L1 offset | Receipt at | Latest checkpoint | Finalized checkpoint | A waits | A and B wait |
| ---------------------------- | ---------- | ----------------: | -------------------: | ------: | -----------: |
| 2 / 0                        | None       |                 5 |                    5 |       9 |            8 |
| 3 / 1, X                     | 3          |                 6 |                    5 |       9 |            8 |
| 3 / 1, Y                     | None       |                 5 |                    5 |       9 |            8 |
| 4 / 2                        | 4          |                 6 |                    5 |       9 |            8 |
| 5 / 3                        | 4          |                 6 |                    5 |       9 |            8 |
| 5 / 3, release B             | 4          |                 6 |                    5 |       9 |            9 |
| 6 / 4                        | 4          |                 6 |                    6 |      10 |           10 |

When A and B both wait, inspect the signed prevotes on the surviving
branch at 3. A and B vote nil in a round where C and D vote for the
same block. This window establishes a split on that branch. Other
samples check heights without requiring a separate split at each one.
Release B to the last finalized pin at checkpoint 5.
This enables 9 even though the landing of 6 is still pending.
With X the release occurs at 4 / 2 and 6 becomes final at 5 / 3.

Once C reaches 10, either leave A online or repeat the restart above.
In both cases let A read **the surviving block at L1 offset 3**.
With X, A sees checkpoint 6 and catches up to 10. With Y, A sees
checkpoint 5 and applies 9. It needs a second read at offset 4 to
apply 10. Stop B and check the signatures of A, C and D for 11 in 12.

Open [RecoveryBranchTrace](alignment/RecoveryBranchTrace.tla) at
`BranchNext`. One TLC state contains the L1 chain and all four peers.
The model reuses the L1 actions of
[RecoveryReturnTrace](alignment/RecoveryReturnTrace.tla) with checkpoints
8 and 9 mapped to 5 and 6. [RecoveryViewsTrace](alignment/RecoveryViewsTrace.tla)
supplies the live peers. Follow `ReleaseB`, then `Ready`. The journal
records a joint sample at each L1 boundary and a separate peer sample
when B advances. At finality a single transition writes two rows.
`BranchOrder` checks both, including the receipt in the first row.
`BranchProgress` assumes the scheduled actions eventually run.

The [driver](alignment/recovery_branch.py) passes only the three
choices to the client. In the other direction it preserves the peer
step observed with each pair of Inbox reads. The [Rust observer](alignment/recovery_view_branch.rs)
also verifies the eight storage words under both L1 state roots.
The generation stays fixed. The record for 6 must disappear from
latest on Y and remain absent from finalized until the retry settles.
These checks use real headers and storage proofs locally. The TLA+
journal records the resulting checkpoints, receipt and peer state.
Finality never moves back.

#### Can the same two validators decide without B?

Repeat [the replacement](#what-if-the-first-landing-disappears-while-a-is-waiting)
with two different staking snapshots. Hold A and B at checkpoint 4.
C and D see checkpoint 5. At the unsettled limit of four, only C and D
can prevote for a proposal that advances the anchor to 5.

```sh
python3 alignment/recovery_weight.py "$TLA2TOOLS_JAR" --traces
```

| Power of A, B, C, D | Ready power | Before B reads 5 | Prevotes for the decision at 9 | After B reads 5 |
| ------------------- | ----------: | ---------------- | ------------------------------ | --------------- |
| 1, 1, 2, 2          |         4/6 | Tip 8            | B, C, D                        | Tip 9           |
| 1, 1, 2, 3          |         5/7 | Tip 9            | C, D                           | Tip 9           |

The first line is exactly two thirds. In a round on the surviving
branch, A and B prevote nil while C and D prevote the same block.
Only after B advances can the network decide 9. In the second line,
both delayed peers can store 9 while their apps and execution clients
are still at 8. A precommit may come from a validator that prevoted
nil. The table reports prevotes in the deciding round, not signatures
counted at the next height.

A and B are honest validators with delayed reads. The first run delays
exactly a third of the power. It measures the decision threshold and
keeps the assumption of strictly less than a third faulty power.

**Where do the powers come from?** The
[fixture](alignment/recovery_weight_setup.rs) approves tokens and
registers four bonds on L2 through block 3. One unit in the table is
the voting power of a minimum stake. The fixture checks the conversion
for all three amounts. It sets the minimum total to the sum of all four
stakes and recovers at checkpoint 3. The first two blocks after recovery,
4 and 5, still have equal fallback power. The full store at 4 determines
the candidate set for 6. Check the raw snapshot on all four execution
clients against the actual registration seats. Compare the signing sets
and commits around activation, including the case where the same keys
now have different power.

**What does TLC decide?** In [RecoveryWeightTrace](alignment/RecoveryWeightTrace.tla)
follow `Poll`, `Decide`, `Store` and `Apply`. They can interleave. The model
starts after committee activation and the landing of 5. It reuses the
one-block replacement and retry from [RecoveryReturnTrace](alignment/RecoveryReturnTrace.tla).
`WeightOrder` checks when each checkpoint can become final using the slot
number, independently of the Inbox read. `WeightProgress` assumes the
scheduled reads and L1 steps eventually run. B advances to 5 just before
6 becomes final. Both delayed readers then see 6 and reach 10.

[Compare](alignment/recovery_weight.py) the samples with the
[four peers](alignment/recovery_weight.rs) and their signed WAL votes.
The implementation also stops B after 10 and checks the commits through
11 against their successors. The archive uses a two-second G0 commit
interval to allow the registrations. G1 keeps its original interval.
The weights stay fixed during the L1 replacement. These cases model
delayed reads by honest validators. They assume no faulty voting power
and make no claim about the time to reach a decision.

#### Which block first votes with the new powers?

Keep the [four registrations](#can-the-same-two-validators-decide-without-b)
with powers 1, 1, 2 and 3. At block 8 the last checkpoint is 4.
The Inbox minimum equals the total stake S. Change the minimum in
an L1 block X. Either keep X or replace it with an empty sibling Y
while X is still two blocks ahead of the finalized tip.

```sh
python3 alignment/recovery_threshold.py "$TLA2TOOLS_JAR" --traces
```

At first only the latest Inbox reads the new value. On Y the receipt
disappears and both Inbox reads return S. After the landing of 5 is
final, the unsettled limit forces block 9 to move its anchor. This is
the first L2 block that can read X or Y. The [Inbox setter](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L363-L367)
does not update CometBFT directly. Follow the [app's selection](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L206-L253)
and [validator updates](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L78-L94).
The signing power changes at 11 under [COMM-4.3-19](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L210-L218).

| Minimum in X          | L1 choice | Decision at 9 for block 11    | C and D at 11 | With A still at checkpoint 6 |
| --------------------- | --------- | ----------------------------- | ------------: | ---------------------------- |
| S minus one base unit | Keep X    | Candidate                     |           5/7 | Decide 11                    |
| S plus one base unit  | Keep X    | Fallback, stake below minimum |           2/4 | Wait at 10                   |
| Maximum uint256       | Keep X    | Forced fallback               |           2/4 | Wait at 10                   |
| Any of the three      | Replace X | Candidate at equality         |           5/7 | Decide 11                    |

Stop B after block 10. Let C and D see checkpoint 7 while A still sees 6. When fallback applies, the signed logs must show A prevoting nil
and C and D prevoting the same block in a common round before A moves.
Once A reads 7, A, C and D decide 11. With the candidate, A can store
11 while its app and execution client are still at 10. Both paths
continue to 12 to check the commit included by the successor.

**Which evidence distinguishes the two fallback paths?** The
[L1 observer](alignment/recovery_threshold_l1.rs) checks the receipt,
block identities and minimum at both canonical pins. It reads the
stored reason as well as the minimum in the anchor. For an ordinary
increase the app records S. For the maximum it records no total.
The [network observer](alignment/recovery_threshold.rs) compares CometBFT
at the tip and its successor with the app states that selected them.
The current app supplies the set two heights ahead. These keys are
the same in both sets, so compare their individual powers. CometBFT
sorts the validators by power and then by address. The [WAL reader](alignment/testdata/view_votes.go)
requires a stable index within each height. The [observer](alignment/recovery_view_votes.rs)
matches it to that height's validator list, including votes written
after the end marker. A key can change index between blocks 10 and 11.

In [RecoveryThresholdTrace](alignment/RecoveryThresholdTrace.tla),
`Decide` shifts the two scheduled sets forward. A's poll, block storage
and application can interleave with a decision. `ThresholdOrder` checks
each observation against the input schedule. `ThresholdProgress`
assumes that the scheduled steps, including A's release, eventually
run. The [driver](alignment/recovery_threshold.py) sends only the
minimum choice and the replacement bit. Native runs use separate
networks and swap A and B. The model compares observations at the
boundaries of a wait. Signed round and commit checks run separately.

#### Which two keys sign block 11?

Keep the minimum at the maximum uint256 value. Each fallback key
has one vote. With two keys, a commit requires both. In generation 1,
block 6 selects A and B for block 8.

```sh
python3 alignment/recovery_roster.py "$TLA2TOOLS_JAR" --traces
```

At checkpoint 4, block 8 is the last block the unsettled limit allows.
The [owner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L355-L360)
writes A and C in L1 block X, then C and D in the next block Y.
Both blocks are still ahead of finality. Keep the branch or replace
its last one or two blocks with empty siblings at the same heights.
The finalized block stays fixed during replacement.

| L1 suffix    | Receipts | Signers at 9 and 10 | Updates at 9                | Signers at 11 |
| ------------ | -------- | ------------------- | --------------------------- | ------------- |
| X, Y         | Both     | A, B                | Remove A and B, add C and D | C, D          |
| X, empty     | X        | A, B                | Remove B, add C             | A, C          |
| Empty, empty | Neither  | A, B                | None                        | A, B          |

After checkpoint 5 finalizes, block 9 moves the anchor past both slots.
[COMM-4.3-18 and 19](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L217-L218)
connect the surviving list to the vote two heights later. The
[L1 observer](alignment/recovery_roster_l1.rs) compares canonical
blocks, receipts, lists and hashes. The [peer observer](alignment/recovery_roster.rs)
reads the app's selection and CometBFT's current and next sets on
every peer. At the tip, CometBFT can report only the locally seen
commit. Advance to 12 to check which votes for 11 the chain includes.

**Why check the updates separately?** The same final pair could hide
a redundant update to a key that stayed. Under [COMM-4.3-13](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L213),
`FinalizeBlock` reports the difference between the next two sets.
For X alone, A stays and must be absent from the update list. Each
peer supplies `added` and `removed` from [block results](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/test-harness/src/cometbft.rs#L151-L172).
TLC computes both from the sets for H + 1 and H + 2. At 10 both
masks must be empty even though the signers of 10 and 11 differ
on the first two branches.

In [RecoveryRosterTrace](alignment/RecoveryRosterTrace.tla), `Vote`
accepts the two votes in either order. `Decide` moves each selected
pair through the two heights. `RosterOrder` checks the observations
against the replacement depth and step. `RosterProgress` preserves
the finalized prefix and assumes weak fairness of the scheduled steps.
This covers the handover with all four nodes caught up.

The [driver](alignment/recovery_roster.py) sends only the replacement
depth. The native run assigns A through D to peers 0 through 3.
The driven run reverses this order. For each depth the two runs
use disjoint pairs of peers at 11. To read a trace, add 1 for A,
2 for B, 4 for C and 8 for D. For example, 12 at `voters` in block
11 and 12 at `prior` in block 12 both mean C and D. Zero at `prior` for block 8 means
that the trace starts there.

**What if C restarts before the switch?** The driver runs each history
on two fresh networks. The first keeps all four nodes online. On the
second it stops C's app and CometBFT after block 9, reopens them, then
does the same after 10. The EL stays up and the next landing waits.
The two rows below show the case where only X survives.

| C reopens after | ABCI height | Checkpoint | Signers of this block | Next block | Two blocks later |
| --------------: | ----------: | ---------: | --------------------- | ---------- | ---------------- |
|               9 |           9 |          5 | A, B                  | A, B       | A, C             |
|              10 |          10 |          6 | A, B                  | A, C       | A, C             |

Before CometBFT starts, the [fixture](alignment/recovery_roster.rs)
checks the reopened app's height, hash, signer status and trust target.
After launch, look for `ETNA-SYNC`. Its two flags are the first and last
`catching_up` readings. CometBFT can report the correct stored height H
while [validators](https://github.com/cometbft/cometbft/blob/v0.40.1/rpc/core/consensus.go#L21-L30)
still [stops at H](https://github.com/cometbft/cometbft/blob/v0.40.1/rpc/core/env.go#L199-L205).
The test waits for [block sync to finish](https://github.com/cometbft/cometbft/blob/v0.40.1/rpc/core/status.go#L54-L67)
at that same height before asking for the set at H + 1.

`ETNA-REOPEN` prints C's physical peer, the six columns above and the
launch route. Route 1 means CometBFT started directly with the validator
key. It does not mean C signed the last block. All 18 fields of the
sample must match across the restart. The full histories must match
through the commit carried by block 12. The model sees an unchanged
state during these pauses.

#### What if C misses block 10?

Run the same [four-node setup](#which-two-keys-sign-block-11). Stop
C's app and CometBFT just after 9. Leave its EL at 9. This time the
other nodes keep going. A and B sign 10 on all three L1 branches.
The choice of pair first affects progress when checkpoint 7 allows block 11.

```sh
python3 alignment/recovery_offline.py "$TLA2TOOLS_JAR" --traces
```

| Surviving updates | Pair at 11 | While C is away at checkpoint 7   | Votes for 11 carried by 12 |
| ----------------- | ---------- | --------------------------------- | -------------------------- |
| X and Y           | C, D       | Only D prevotes. Tip stays at 10. | C, D                       |
| X                 | A, C       | Only A prevotes. Tip stays at 10. | A, C                       |
| Neither           | A, B       | A and B commit 11.                | A, B                       |

**Read one trace.** Pick `depth = 1` and `timing = 1`. Compare three
different heights at phase 4. C's ABCI `Info` reports its last saved
block 9. That block anchored checkpoint 5. The reopened app can
already authenticate checkpoint 7 against its retained history.
Its [trust target](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522-L524)
therefore permits a direct launch with the key. C must still apply
block 10 with its own anchor at 6 before it can participate at 11.

| Phase | Event                      | Finalized checkpoint | Chain tip | C's app and EL | C's saved anchor | C's trust target |
| ----: | -------------------------- | -------------------: | --------: | -------------: | ---------------: | ---------------: |
|     0 | Before stopping C          |                    5 |         9 |              9 |                5 |                5 |
|     1 | C stops                    |                    5 |         9 |              9 |                5 |              Off |
|     2 | A and B commit 10          |                    6 |        10 |              9 |                5 |              Off |
|     3 | A prevotes at 11           |                    7 |        10 |              9 |                5 |              Off |
|     4 | C reopens before CometBFT  |                    7 |        10 |              9 |                5 |                7 |
|     5 | C catches up, A and C sign |                    7 |        11 |             11 |                7 |                7 |
|     7 | The next block confirms 11 |                    8 |        12 |             12 |                8 |                8 |

For `timing = 0`, reopen at checkpoint 6 instead. Skip phase 3, finish
phase 5 at 10 and record 11 separately at phase 6. For `timing = 2`,
repeat the late return with a shorter EL. For `timing = 3`,
[stop one block earlier](#what-if-c-never-saved-block-9). The
[driver](alignment/recovery_offline.py) passes only `depth` and
`timing` to Rust. The native tests pick their own inputs and
reverse the physical assignment of the four roles relative to the
driven runs. Each history has seven observations.

**Is the chain waiting for L1 or for a vote?** Whenever C is late and
belongs to the active pair, the [observer](alignment/recovery_offline.rs) checks that all
three live apps have matched checkpoint 7. It samples CometBFT twice,
two seconds apart. Each entry of `ETNA-WAIT` gives the peer, height,
round, prevote mask and precommit mask. All six readings must show
the same round at 11 and no precommits. A signed nil prevote fills a
slot. An empty slot does not. One of two votes cannot start the
[prevote wait timer](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2359-L2373).
Outside these samples the `prevotes` and `precommits` columns are zero.

At phase 5, `ETNA-SYNC` records C's peer slot and checks that
`catching_up` is false at the expected tip. The [switch to consensus](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/reactor.go#L121-L149)
can happen earlier. When C signs 11, it has already left block sync.
A separate status read checks C's validator address. The fixture
compares the execution envelope of each missed block and all five
retained app states with an online peer. The
[model](alignment/RecoveryOfflineTrace.tla) advances C's EL and app
separately during catch-up. The comparison checks the handshake and
the resulting states. It does not observe every intermediate write
or model round retries.

[COMM-4.3-20](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L219)
requires fallback holders to stay online. This exercise deliberately
interrupts one honest node. When C is selected, half the signing
power is unavailable. `OfflineProgress` assumes C returns and the
scheduled steps, including landings and vote delivery, make progress
under weak fairness. It gives no deadline for the return or decision.

#### Which state does C report if its EL ends at 8?

Compare phases 3 and 4 for `depth = 1` in the same run. C's app and
CometBFT have saved 9 and the other peers are waiting for C at 11.
With `timing = 2`, the [fixture](alignment/recovery_offline.rs)
replaces only C's EL with an isolated copy of the chain through 8.
After restarting that EL, it checks the canonical headers and
historical state availability at heights 5–8, verifies that 9 is
absent and reads the latest, safe and finalized tags at 8, 8 and 4.
C's five app files, signing state and consensus WAL are still present.

| Phase 4 observation                   | Original EL (`timing = 1`) | Shorter EL (`timing = 2`) |
| ------------------------------------- | -------------------------- | ------------------------- |
| Newest app file, anchor, pair for 11  | 9, 5, A and C              | 9, 5, A and C             |
| EL head and ABCI `Info` height        | 9                          | 8                         |
| Running app's anchor (`open_anchor`)  | 5                          | 4                         |
| Running app's selection (`open_keys`) | A and C for 11             | A and B for 10            |
| Checkpoint matched on finalized L1    | 7                          | 7                         |

The app [chooses the newest common state](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L50-L104)
before serving ABCI. In the model, `peer.disk` stays at 9 while
`Open` sets `peer.cursor` to 8. The [startup observer](alignment/recovery_roster.rs)
compares the running app's fallback hash with the L1 list at its own
anchor and checks the saved files separately. The two reported pairs
refer to different heights.

**Which component replays 9?** Look for `ETNA-HANDSHAKE` at phase 5.
The [observer](alignment/recovery_view_replay.rs) reads complete
consensus messages from this launch. The first field identifies C's
physical slot. Read the other four fields as follows.

| EL on return | App height from Comet's Info call | Comet block store | Comet state | Block applied during handshake (`replayed`) |
| ------------ | --------------------------------: | ----------------: | ----------: | ------------------------------------------: |
| Original     |                                 9 |                 9 |           9 |                                    0 (none) |
| Shorter      |                                 8 |                 9 |           9 |                                           9 |

The [handshaker](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L402-L416)
already has the state at 9. When the app reports 8, Comet
[applies 9 to the app](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L482-L516).
The completion message pairs the **initial** Info height with the
**resulting** app hash. Check both hashes against the retained files.
In [the interrupted decision](#can-a-precommit-before-it-can-apply-the-block),
the app also reports 8 but Comet state is still at 8. That path
replays the last block to advance Comet state too.

In `OfflineNext`, applying the block already on disk records a
handshake replay. Applying later blocks during catch-up leaves that
record alone. Only phase 5 exports it. Replaying 9 restores the
selection for 11.
After catch-up, C's execution headers from 9 through the tip must match
the envelopes on an online peer. Block 12 confirms the same votes for
11 with either EL. This test keeps the original CometBFT home and a
common app and EL state. A fresh join follows a different path.

#### What if C never saved block 9?

Keep `depth = 1` and compare the two returns that report 8. With
`timing = 3`, stop C after the two L1 writes and the replacement
but before landing checkpoint 5. At phase 0 all four peers have 8.
At phase 1 the three online peers have 9. They see the selection
of A and C for 11 while C still holds A and B for 10.

| Observation                                  | Shorter EL (`timing = 2`) | Earlier stop (`timing = 3`) |
| -------------------------------------------- | ------------------------- | --------------------------- |
| Latest app file when C reopens               | 9                         | 8                           |
| App height, Comet block store, Comet state   | 8, 9, 9                   | 8, 8, 8                     |
| Block applied during handshake               | 9                         | None                        |
| First block missing from Comet's block store | 10                        | 9                           |
| Votes for 11 confirmed in 12                 | A and C                   | A and C                     |

For the earlier stop, the [fixture](alignment/recovery_offline.rs)
checks before launch that C lacks the app file, execution header
and execution state for 9. The handshake ends with the hash at 8.
During catch-up C applies 9 for the first time. Compare the saved app
state at 9 with the state an online peer held just after 9, then check
C's Comet validator set at 11.
Reading only the latest file would miss a selection first recorded at 10.
The comparison observes local stores and the handshake. It does not
identify which peer delivered a block or time its delivery.

#### Can C start with its key at 8?

Stop C at 8 with its signing state and WAL intact. Keep both
owner writes or replace just the last one. C belongs to the pair
that will sign 11 in either case. While A and B sign 9 and 10,
C's app and EL stay at 8. At checkpoint 6, have the
[batch builder](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/batch.rs#L94-L109)
land blocks 7 through 8 or 7 through 9 in one transaction. The
three running peers match the new checkpoint but still lack C's
vote. Repeat the [two readings at 11](#what-if-c-misses-block-10).

```sh
python3 alignment/recovery_key_return.py "$TLA2TOOLS_JAR" --traces
```

| Observation                                | Land through 8 | Land through 9                  |
| ------------------------------------------ | -------------- | ------------------------------- |
| C's `Info` before launching CometBFT       | 8              | 8                               |
| C's app after reading the finalized target | Ready          | Catching up                     |
| Launcher log since this start              | Start with key | Follow, restart, start with key |
| Signing set confirmed in block 12          | CD or AC       | CD or AC                        |
| Final tip at the unsettled limit           | 12             | 13                              |

The [app](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L149-L187)
needs the committed block with the target's EL and Comet hashes.
An execution header alone cannot release the key.
The [launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L201-L225)
also checks whether the signer can resume with these stores.
The [fixture](alignment/recovery_key_return.rs) waits for the app
to read the landing before it starts CometBFT. It checks the target
against both chains, reads the [new launch messages](alignment/recovery_catchup.rs)
and checks C's identity and the saved selection at 9 after catch-up.

The [driver](alignment/recovery_key_return.py) passes just the
replacement depth and batch endpoint. Read the four rows in order.
At step 0 the live tip is 10. At 1 the batch has finalized. At 2
C's app has reopened. At 3 C has returned to consensus. The first
three `voters` masks come from the commit for 9 carried in 10. The
last comes from the commit for 11 carried in 12, even at tip 13.
Both owner writes give CD. Replacing the last gives AC.

The [model](alignment/RecoveryKeyReturnTrace.tla) reuses the stop
and catch-up transitions. It assumes one matching history and allows
the follower to match and restart at 9 or 10. The observed
`matched` column uses the ready phase and target from app status.
`route` distinguishes direct launch (1) from a restart (2).
A zero in either column means the row records no match or route.
The two status reads and the log order do not pinpoint the restart
height. As in the earlier stop, progress assumes that C returns
and the remaining steps run under weak fairness.

#### Does every lander stop on the same fork?

It depends on when the lander polls L1. Run the
[process comparison](alignment/recovery_cli.py) on the same client revision.

```sh
python3 alignment/recovery_cli.py "$TLA2TOOLS_JAR" --revision "$pin" --traces
```

The [fixture](alignment/recovery_cli.rs) launches the actual
`taiko-client lander` binary with a controlled Comet endpoint. At
checkpoint 0 or 2 the first status request fails temporarily. Two idle
polls succeed. The fourth request waits while the owner recovers on
A. [The runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L147)
has already read the shared L1 parent P for that poll. Changing only
when the reply returns gives two outcomes.

- **Reply on A.** The next poll sees generation 1 while Comet still
  serves generation 0. The [command](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/bin/client/src/commands/lander.rs#L101-L107)
  propagates the mismatch. The [process exits with code 1](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/bin/client/src/main.rs#L17-L22).
  An immediate restart on A exits for the same reason. The fixture
  starts a new process once B has replaced A.
- **Reply on B.** A disappears before the next poll. The original
  process keeps running and observes generation 0 on B.

Each process on B polls at least twice before the fixture exposes
blocks through height 4. Each lands once, with the expected statement,
checkpoint hash and sender nonce. Both stop cleanly on request.

The two `ETNA` rows give the starting checkpoint, whether the reply
waited for B, the branch (1 for A or 2 for B), and the checkpoint,
generation and recovery nonce at latest and at finalized. The final
field is 2 for a mismatch, 1 for continued polling or 0 when the
process never polled A. The test still reads the contracts on A.

These controls reuse the first two observations of `[0,2,0]` and
`[2,2,0]` above. Anvil puts P two blocks behind latest, so the fixture
omits the third empty block of each plan. The missing poll, exit codes,
restarts and the later landing on B are additional process checks.
The CLI starts with a clean environment. The test parent sets invalid
prover and signer URLs so that accidental inheritance fails at startup.
The harness uses a dummy proof and a statement-checking mock verifier.
It does not simulate a supervisor or measure how often a poll catches A.

#### When the new key list is missing

Run `python3 check.py "$TLA2TOOLS_JAR" --scenario FallbackKeys --traces`
and the same `alignment/client.py` command above. X changes the anchor at
height 42. It proves a new list hash. The local node initially has only the old
list. [ProcessProposal](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L109-L124)
prefetches the list after validating the payload. [FinalizeBlock](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L211-L253)
decides who signs 44 from the executed block and its anchor. The committee
at 43 was already determined at 41.

| Mode | Local L1 when judging X | Set for 44 | Where the call waits at 42                       | List saved at 42 |
| ---- | ----------------------- | ---------- | ------------------------------------------------ | ---------------- |
| 14   | Final                   | Fallback   | ProcessProposal until the indexed event arrives  | Yes              |
| 15   | Behind                  | Fallback   | FinalizeBlock after the EL takes X as head       | Yes              |
| 16   | Final                   | Candidate  | ProcessProposal until the Inbox returns the list | Yes              |
| 17   | Behind                  | Candidate  | Neither call waits for the list                  | No               |

In modes 15 and 17 A rejects X immediately. Peers decide X independently.
The L1 view catches up before the cold FinalizeBlock call. Mode 17 can
use the candidate without reading the list. In modes 14 and 16 the
[Rust fixture](alignment/fallback.rs) also probes PrepareProposal for a
placeholder before judging a peer block. The probe has no modeled vote.
The same ProcessProposal call stays open across a failed log query and
an empty result. The test checks the anchor hash and log topic, the exact
validator update over the previous set and the saved state after Commit.

[FallbackTrace](alignment/FallbackTrace.tla) reports
`mode step status disk el pending source held pin`. Step 15 samples a blocked
proposal, 16 its return (1 accept, 2 reject), 17 a blocked finalization,
18 the response and 19 Commit. During a blocked call only the app store
and mock EL head are sampled. Zeroes in the other output fields denote
no response yet. At 16, `held` reports the prefetch. At 18 and 19 it
reports the list in pending and committed state respectively. Source 1
means fallback and 2 means candidate.

Modes 17–20 also check the next two heights. Peers decide 43, which
A also executes cold with a usable candidate. Commit still saves no list
(20). At 44, [PrepareProposal](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/prepare.rs#L100-L113)
requires the list even on the inherited anchor. While it is missing A
returns a placeholder (21, status 2). When the Inbox serves it, A builds
an envelope and accepts it without another list read (22, status 1).
Here `held` reports the process cache. The store remains at 43. Mode 17
stops the ABCI comparison here. The original voting fixture assumes
the list remains obtainable across a restart after the first vote.

In the full model, A waiting with exactly a third at 42 prevents a
decision (`NoListThird`). With a quarter it can return after peers decide
X (`NoListLate`). B alone can decide 43 while A is still applying 42.
After the list arrives, A can catch up through 43. In the cold candidate
case A can already reach 43, but cannot vote for a block at 44 until
the build succeeds (`NoListCandidate`, `NoListInherited`). Empty rounds
and their nil signatures stutter. A restart can require another trust read. No
fairness assumption forces the list or that read to arrive. Peer power
is symbolic. The ABCI comparison checks the actual validator updates
and omits CometBFT round timing.

#### Restart with the inherited list at height 44

After step 22 the fixture withdraws the Inbox reply. At the three restart
points the same anchor proves the same list hash. Only Commit saves the
list to the app store. The candidate remains usable throughout.

| Mode | Restart point                                   | App store / EL at reopen | What the fresh app can do                                                                                                                               |
| ---- | ----------------------------------------------- | ------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 18   | After preparation and acceptance, before voting | 43 / 43                  | Trust can recover while the list is missing. Preparing again returns a placeholder until the Inbox serves the list a second time.                       |
| 19   | After Commit                                    | 44 / 44                  | The committed list survives even while trust is pending. A direct prefetch uses it without a list RPC.                                                  |
| 20   | After FinalizeBlock, before Commit              | 43 / 44                  | Replay the same decision with no cached verdict or list. The candidate still determines the validators for 46. Commit saves height 44 without the list. |

Step 23 [reopens the app](alignment/restart.rs) on the same store and aligns
it with the mock EL. The old worker matched checkpoint 40 at L1 block 100.
The checkpoint height is unchanged, but the [fresh worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L188-L208)
looks it up at the latest finalized block. Steps 24 and 25 report that
block in `pin` (101, block 66 in Rust). Other steps report zero. The first
lookup fails and the second succeeds. At steps 23–25 `status` reports trust
readiness (0, 0, 1). The failed lookup leaves the core model unchanged.
Rust checks the actual read and target hashes. Neither lookup fetches a list.

Step 26 produces a pending response with the list, and 27 commits the
current pending state. Step 29 replays FinalizeBlock cold. At 26 and 29
`status` reports the [forkchoice safe hash](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L424-L427)
as height 44 for the head or zero for unknown. The replay sends 44 only
if trust recovered before that call. Rust also checks the head and finalized
hashes. On these paths `held` covers the process cache, pending state or
committed state. Rust checks each location separately.

In mode 20 the trust lookup pair can run before replay, between replay and
Commit, or after Commit. [Signer selection](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L211-L253)
can return a candidate without the optional list. Rust requires identical
FinalizeBlock responses and compares the entire pending state after removing
only that list from the first result. Step 28 calls the [prefetch helper](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/preparation_cache.rs#L46-L64)
on the committed anchor. It succeeds locally in mode 19 (status 1). In
mode 20 it queries the Inbox and reports the missing list (status 2).
Modes 19 and 20 stop here.

Follow `NoTrustedWait`, `NoStoredUntrusted` and `NoColdListCommit` to compare
the three outcomes. These traces exercise the Rust app on a temporary store
with mock L1 and EL. They supply a decided request directly and do not test
process scheduling, WAL replay or power-loss durability.

#### From a missing list at 44 to the fallback set for 47

Run `python3 check.py "$TLA2TOOLS_JAR" --scenario FallbackHandover --traces`.
[HandoverKeys](HandoverKeys.tla) continues the same history with `U = 5`.
At 45 the inherited checkpoint at 40 is still usable, exactly at the
limit. Trust recovers after Commit at 44. Modes 21–23 use the cold replay
from mode 20. Mode 24 keeps the list saved before the restart in mode 19.
All four skip the direct prefetch probe at step 28. Two candidate keys
sign 44 and 45 (source 2). FinalizeBlock at 44 selects three different
candidate keys for 46 (source 3). A restart before Commit drops the
pending choice. Replay must return the same updates. The test supplies
an all-present LastCommit from the signers of 44 on the requests at 45.

| Mode | First call at 45 | While the list is unavailable                                             | When a list is available                                                          |
| ---- | ---------------- | ------------------------------------------------------------------------- | --------------------------------------------------------------------------------- |
| 21   | PrepareProposal  | Returns an empty proposal before building a payload (30, status 2).       | A retry builds an envelope. ProcessProposal accepts it from cache (31, status 1). |
| 22   | ProcessProposal  | Checks the payload and keeps the call open. The EL head stays at 44 (32). | The same call accepts the peer envelope (33, status 1).                           |
| 23   | FinalizeBlock    | Updates forkchoice to 45, then waits with the store at 44 (34).           | The same call returns the validator updates (35).                                 |
| 24   | FinalizeBlock    | The stored list is already available.                                     | Returns the updates without a list RPC (35).                                      |

Compare [proposal validation](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L113-L124)
with [finalization](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L77-L92).
At steps 32 and 34, `disk` and `el` are live observations. The caller has
no new response, so `pending` is zero and `source` and `held` refer to
the committed state. For 21 and 22 the test withdraws the list again
before finalization. In all four histories step 35 reports a pending
fallback set with the store still at 44. Step 36 commits it at 45.

The model takes candidate usability as an input. The [ABCI test](alignment/fallback.rs)
supplies a mock post-state with total stake 999 against a minimum of
1,000. These are test inputs and do not model staking contract execution.
The candidate selected at 44 still signs 46. Under
[COMM-4.3-8b and COMM-4.3-13](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L210-L214),
45 selects the set for 47. Rust checks that the three keys for 46 receive
power zero and the three fallback keys receive power one. Delivery of the
decision at 45 and the missing list are optional inputs. This comparison
ends at Commit(45) and does not run CometBFT voting at 45–47.

#### Which committee actually signs after the handover?

Run the model and the comparison separately. The second command needs
the Rust client dependencies and the Go toolchain and module cache for
the Etna launcher with stock CometBFT v0.40.1.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario CommitteeRotation --traces
python3 alignment/rotation.py "$TLA2TOOLS_JAR" --traces
```

[Rotation](Rotation.tla) follows the stored-list path above with `U = 12`.
The anchor and checkpoint stay fixed. A first proposal at 44 has no list
and returns a placeholder. A retry succeeds. The app commits the list,
loses the Inbox reply and reopens. At 45 a decided block arrives without
a local proposal verdict. The app uses its committed list when the
candidate is unusable.

Read the [trace](alignment/RotationTrace.tla) after block H as follows.
`signing`, `active` and `queued` are the sets for H, H + 1 and H + 2.
The [ABCI delta](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L210-L214)
transforms the second into the third. `source` records the app's choice
for H + 2 (1 fallback, 2 candidate). `updates` counts changed keys.
[CometBFT](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L737-L801)
moves `changed` to H + 2 only for a nonempty update. The comparison
adds 39 to client L2 heights for modes 1–6. Each row also carries
`start`, `checkpoint`, `pin` and `limit` from the committed app and
configuration. The L1 pin uses a separate offset of 35.

| Signing height | Set tag | Powers in delivery order | First strict quorum |
| -------------- | ------- | ------------------------ | ------------------- |
| 44 and 45      | 2       | 7, 5                     | 12 of 12            |
| 46             | 3       | 8, 6, 4                  | 14 of 18            |
| 47             | 1       | 1, 1, 1                  | 3 of 3              |
| 48 in mode 3   | 4       | 7, 4, 1                  | 11 of 12            |

Start with `NoExactTwoThirds`. Two votes suffice at 46. At 47 two
votes reach exactly two thirds and the third is required. The model
counts matching precommits individually from 46 until the first strict
quorum. The [Go fixture](alignment/testdata/rotation_test.go) adds all votes at
each height from 44 through 49 in validator index order. It checks the
threshold after each vote and verifies the resulting commit. It reloads
the sets, block headers, seen commits and saved responses. The
[Rust app](alignment/rotation.rs) checks each key and power in the delta
before encoding. Go checks the decoded delta independently.

| Mode | What changes after the common selection for 47                                                                                   |
| ---- | -------------------------------------------------------------------------------------------------------------------------------- |
| 1    | Fallback continues through 49.                                                                                                   |
| 2    | At 47 a usable candidate returns. Five updates select set 2 for 49.                                                              |
| 3    | At 46 one key stays unchanged, one changes power, one leaves and one joins. Three updates select set 4 for 48.                   |
| 4    | At 46 the candidate has the same keys and powers as fallback. The source changes, the update is empty and `changed` stays at 47. |
| 5, 6 | Interrupt mode 1 at 45 after storing the response, before or after ABCI Commit respectively. Both resume through 49.             |

In modes 5 and 6 step 50 is an observation between 44 and 45, not a
block height. Comet has stored block 45 and its six updates but its state
still reports 44. Set tags and `changed` describe that state. `app` and
`source` describe the reopened app. The [handshake](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L416-L451)
sees Info at 44 in mode 5 and repeats FinalizeBlock and Commit once.
At 45 in mode 6 it uses the saved response with no such app calls.
`calls` on row 45 counts replayed FinalizeBlock calls. Both paths must
reproduce the saved response bytes and the original app state.

[The comparison](alignment/rotation.py) drives the stock block executor
over a local ABCI socket. The parent at 43 has a synthetic part set.
Rust uses temporary files and Go uses in-memory stores. L1 and EL replies
are fixtures, including the stake and member snapshots. These consecutive
changes exercise the consumer. In [STAKE-4.2-7 and 7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L185),
only a full store changes the records and total. The interruption is at a
call boundary and assumes trust recovers. It does not exercise process
termination, disk durability, network scheduling or WAL replay.

#### Which snapshot reaches the committee at the 128-block boundary?

Use the same [protocol model](Etna.tla), the Rust and Go prerequisites
for committee rotation and the Forge setup for the Inbox comparison. Run

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario SnapshotBoundary --traces
python3 check.py "$TLA2TOOLS_JAR" --scenario SnapshotReplay --traces
python3 check.py "$TLA2TOOLS_JAR" --scenario SnapshotRelease --traces
python3 alignment/snapshot.py "$TLA2TOOLS_JAR" --traces
```

[Snapshot](Snapshot.tla) supplies the post-state to the same rotation
steps. Here model heights 44–55 correspond to absolute L2 heights 127–138.
The Rust fixture starts at S = 123. It lands 124 on mock L1, checks the
configured fork time and processes a new anchor at 125. The contract
words at 125 and 126 queue set 2 for 127 and 128. The comparison starts
at 127 with that set installed. The full store at 124 still supplies
its two members with combined stake 12. After
the system call in 127 they exit and two new members register with stake
4 and 6. A third registers with 8 **after** the system call in 128.
All amounts are in whole voting power units. The test sets the individual
minimum to one unit and the committee threshold to 12.

| Mode | Skipped system calls | Full store    | What the client selects                                                                                                                |
| ---- | -------------------- | ------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| 7    | None                 | 128, stake 10 | The full store misses the third registration. Fallback starts at 130 and persists in this window.                                      |
| 8    | 128                  | 129, stake 18 | The stale record at 128 selects fallback for 130. The retry includes all three members for 131.                                        |
| 9    | 128 and 129          | 130, stake 18 | The candidate first signs at 132.                                                                                                      |
| 10   | 128 and 130          | 129, stake 18 | The stale height at 130 selects fallback for 132. The height refresh at 131 restores the candidate for 133 without another full store. |

Follow `NoStaleAgain`. Even with enough stored stake, the
[client decision](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/etna-core/src/committee.rs#L91-L133)
checks that the snapshot height equals the block height. In a row for H,
`full` is the last full store, `height` is the last successful call and
`records` identifies stored members even if unusable. Tag 5 is the pair
with total stake 10. `source` and `queued` describe the choice for H + 2.

[Forge](alignment/SnapshotTrace.t.sol) runs the deployed test proxy twice,
once with its own schedule and once with only the mode, height and call
outcome from TLC. The [runner](alignment/snapshot.py) compares the raw
observations. [Rust](alignment/snapshot.rs) checks the Solidity base
slot and [slot order](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/etna-core/src/staking.rs#L40-L57),
decodes all 258 words, selects the set and applies the returned delta.

The [ABCI fixture](alignment/rotation.rs) serves the same words from
the mock EL at the proposed header hash. The [stock CometBFT driver](alignment/testdata/rotation_test.go)
starts at the committed parent 126 and checks each real block height
from 127 through 138. It verifies the header, stored updates, validator
sets, votes and commits. All paths choose fallback at 128. The app must
also record the observed stake and distinguish an insufficient total
from a stale snapshot. The model subtracts 83 from L2 heights, so the
starting height and initial checkpoint have labels 40 and 41. The
comparison checks the generation start, committed anchor and limit on
every row even when a one-block error would leave voting unchanged.
`SnapshotVote` projects these observations from
the same four `SnapshotBoundary` histories. In mode 10 the signers at
130–134 must be fallback, candidate, fallback, candidate, candidate.

`SnapshotReplay` repeats the four histories with either interruption at 128.
Step 59 marks the interruption between labels 44 and 45. CometBFT
has the block and response but its state is still at 127. In modes 11–14
the app is at 127 and the handshake calls FinalizeBlock and Commit once.
In modes 15–18 the app is at 128 and the handshake reuses the saved
response without calling either method on the app. After removing the
cut and replay count each history must match its uninterrupted run.
TLC also checks the independent observations and rejects controls that
change the signing height, quorum, stored state or replay count.

For each of the 20 schedules, the driver delivers block 128 in two
ways. One run applies a decided block without a local verdict. The other
uses PrepareProposal and ProcessProposal before applying the decision.
The app checks for the cached verdict on the first local execution and
checks its absence when the handshake replays the block. The comparison
requires identical committee and recovery observations in both runs.
They count once in TLC because the model observes the decision and its
effects. This comparison does not require identical proposal bytes or
prove that the local proposal would win a consensus round.

#### How many blocks can one new checkpoint release?

At 136 the committed anchor proves checkpoint 124 and the fixture has
used all 12 slots. The next landing advances the checkpoint to 125.
This makes one new slot available to a block carrying a fresh witness.
A second landing advances the checkpoint to 126 after CometBFT saves
its state at 137. All 20 schedules share the following observations.
The table uses absolute heights and omits the optional interruption.

| Step | Observation            | Committed L2 | Anchored checkpoint | L1 included | L1 finalized | Local match | Peer proposal with new witness |
| ---- | ---------------------- | ------------ | ------------------- | ----------- | ------------ | ----------- | ------------------------------ |
| 53   | Limit reached          | 136          | 124                 | 124         | 124          | 124         | —                              |
| 56   | Landing included       | 136          | 124                 | 125         | 124          | 124         | Reject                         |
| 57   | L1 finalized           | 136          | 124                 | 125         | 125          | 124         | Accept                         |
| 58   | Landing record checked | 136          | 124                 | 125         | 125          | 125         | —                              |
| 54   | Block committed        | 137          | 125                 | 125         | 125          | 125         | —                              |
| 60   | Landing included       | 137          | 125                 | 126         | 125          | 125         | Reject                         |
| 61   | L1 finalized           | 137          | 125                 | 126         | 126          | 125         | Accept                         |
| 62   | Landing record checked | 137          | 125                 | 126         | 126          | 126         | —                              |
| 55   | Block committed        | 138          | 126                 | 126         | 126          | 126         | —                              |

These traces append five fields to the committee rows. The first three
encode included, finalized and locally matched L2 heights using the same
offset of 83. `peer` records the witness check (0 for no probe, 1 for
accept and 2 for reject). `blocked` is 1 when the driver probes the next
local proposal and receives an empty placeholder, and 0 when it skips that
probe. The L1 pin uses its own offset of 35. In an uninterrupted run it
moves from 66 to 68 at step 54 and to 69 at step 55.

Each pair of peer checks uses ProcessProposal without a vote. Finality lets
the app validate the witness before the background worker runs. The
app is still ready for the previous target, 124 at step 57 and 125 at step 61. The
model's Trusted predicate measures agreement with the latest finalized
target, so it is false at steps 57 and 61. The comparison records both heights.
The initial anchor check in view stays at 101 while c.final.pin records
the later observations at 103 and 104.

The fixture schedules the local proposal after the poll. Even then a peer
proposal inheriting the old anchor fails. CometBFT applies the local
proposal with the new witness at 137 and again at 138. After reopening the app, the
driver restores the default 64-block anchor interval and hold time.
Both heights fall outside that interval and the old anchor is still
fresh, so the limit itself forces the proposer to move. The driver
checks pauses at 136, 137 and 138, including an attempt to build 139.
At each pause the driver checks that PrepareProposal returns an empty
placeholder and the app reports back pressure before calling the EL.

Follow `NoIncludedAtLimit`, `NoFinalAtLimit`, `NoMatchedAtLimit` and
`NoAdoptedAtLimit` to see the separate steps. The model permits a permanent
pause if the landing, L1 finality or record read never arrives. Once the
worker has matched 125, progress to 137 assumes internal work is fair.
Matching 126 enables the same conditional progress to 138.

#### Restart while changing the anchor

`SnapshotRelease` interrupts Commit at 137. Step 59 now falls between
steps 58 and 54. In modes 23–26 the app already reports L1 pin 68 at
step 59. At this point CometBFT already has the block, votes
and FinalizeBlock response for 137. It still reports state at 136.
The reopened app begins without a cached verdict or trust target.
It checks the new landing against the hashes in its retained state
at 125. The model combines reopen and this successful poll into one step.

| Mode  | Reopened app | Anchored checkpoint | Matched checkpoint | Handshake                                         |
| ----- | ------------ | ------------------- | ------------------ | ------------------------------------------------- |
| 19–22 | 136          | 124                 | 125                | Run FinalizeBlock and Commit once on the app.     |
| 23–26 | 137          | 125                 | 125                | Reuse the saved response without either app call. |

Compare `NoPendingAnchor` with `NoPersistedAnchor`. The first case
retains state 124 until replay commits the block. In the second case the
app has already removed 124. Both histories must retain 125 until 138
commits. The model saves the committee effect and requires the result of
either handshake to equal that effect. The driver compares the response
bytes, each retained height and the two final AppHashes against the
[app store](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L342-L359).
It also compares the full stored app states from 126 through 138 with
the corresponding uninterrupted run for the same delivery of 128.
The app uses a temporary file store with fsync. The interruption occurs
at the ABCI call boundary and does not simulate power loss or a torn write.

The prefix uses a synthetic parent part set, an in-memory CometBFT
store and a test fork configuration. The mock L1 already has a landing
after S when the client checks trust. The test does not exercise the
switch itself, live network timing or a real EL executing transactions.
Skipped calls leave storage unchanged without inducing an EVM failure.
The generation stays at zero and all validators vote. Forge alone checks that
[the next full store](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L338-L351)
remains at 256 through continuous successful calls from 139.

#### Repeat the checkpoint sequence on a local devnet

This optional comparison uses a local Docker daemon and the Go and Rust
dependencies above. Cache the `ANVIL_IMAGE` and
`ALETHIA_RETH_IMAGE` defaults from the pinned
[client test script](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tests/entrypoint.sh#L114-L119).
The runner checks the EL image revision against the client manifest
and builds the pinned launcher. Allow several minutes per devnet.

To check that the devnet actually embeds the selected staking code,
regenerate the fixtures in a disposable checkout at the alignment
revision. Use the protocol dependencies, Solc 0.8.30 and the Foundry
build recorded in `crates/test-harness/contracts/manifest.json`.
From `packages/taiko-client-rs`, point `ALETHIA_RETH_CHECKOUT` at the
revision in `crates/test-harness/contracts/genesis.manifest.json`.
The [generator](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/script/gen_test_harness_artifacts.sh#L56-L125)
rebuilds the L2 predeploys and rewrites the test fixtures.

```sh
bash script/gen_test_harness_artifacts.sh "${ALETHIA_RETH_CHECKOUT:?set ALETHIA_RETH_CHECKOUT}" &&
  git diff --exit-code HEAD -- crates/test-harness/contracts
```

Run the comparison from `packages/formal/etna-tla`.

```sh
python3 alignment/devnet.py "$TLA2TOOLS_JAR" --traces
```

[DevnetTrace](alignment/DevnetTrace.tla) projects only the stable stops
of mode 7 in SnapshotBoundary. The [runner](alignment/devnet.py) gives
the first devnet three checkpoint heights from TLC. A fresh second
devnet uses the [Rust test's](alignment/devnet.rs) own schedule. The
driver uses a private process group. It forwards interrupts, allows
the test harness to clean up and stops any remaining group members
before reaping the leader. This requires Python with POSIX `waitid`
and `WNOWAIT`. It checks that the containers and networks for the
run's unique label are gone.
If cleanup fails, inspect the reported IDs with `docker inspect` and
remove only those that still have the reported test-run label.
Each row reads the app, CometBFT and canonical EL heads, the committed
anchor's checkpoint, the latest and finalized L1 checkpoint heights,
the local trust target, the limit, the backpressure flag and the
matched landing's parent height.
The abstract applied height represents both app and EL at these cuts.

| Checkpoint | Expected stop | Observation                                                      |
| ---------- | ------------- | ---------------------------------------------------------------- |
| 124        | 136           | Freeze the test lander and wait at the limit.                    |
| 125        | 137           | Observe the first release and save the retained states.          |
| 125        | 137           | Stop the node, crash and restart its EL, then run the handshake. |
| 125        | 137           | Retain only app state 125 and let the handshake rebuild 126–137. |
| 126        | 138           | Check the second release and the next pause.                     |

At each stop the test waits for matched trust and backpressure, then
holds the checkpoint for five seconds. It checks the finalized EL block,
Comet block ID, L1 anchor and fallback signing set. The two restarts
must reproduce the full app states at 125–137 and the EL hashes at 1–137.
The EL's recovered height is measured and may vary. The second restart
always replays twelve missing app states.

The test pauses the fake lander and establishes 123 as the initial
parent. For each subsequent checkpoint it sends one transaction to
the local InboxSetter with the parent and both hashes. It checks the
receipt and reads the three words back at the inclusion block and
at the L1 block used by the trust worker. The parent
heights in the five observed records must be 123, 124, 124, 124 and 125.

The projection treats each completed restart as a stutter. The Rust
checks cover intermediate disk states that this projection omits.
Unlike the controlled interruption above, CometBFT has already saved 137. The [client harness](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/test-harness/src/devnet.rs#L47-L65)
starts at genesis with one fallback validator. Its
[anchor interval](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/test-harness/src/app.rs#L228)
is one block. It plants checkpoint records on Anvil using actual EL
and Comet hashes. These observations cover neither Inbox proof acceptance
nor a committee change at 128.

#### Follow L2 staking through four checkpoint releases

Run the shared model, the local ABCI comparison or the optional Docker
comparison. The ABCI comparison also runs CommitteeRotation.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario StakeSwitch --traces
python3 alignment/rotation.py "$TLA2TOOLS_JAR" --traces
python3 alignment/devnet.py "$TLA2TOOLS_JAR" --committee --traces
```

**Which threshold selects the signers for 139?** In `NoLaterStakePin`
the decision for 137 carries checkpoint 125. Before applying that block,
the worker finalizes and matches 126. Apply must still use 125 for the
set that signs 139. The threshold at 126 first affects 140.

[RotationTrace](alignment/RotationTrace.tla) compares both threshold
orders with the [Rust ABCI fixture](alignment/rotation.rs). Match 126
before applying 137 (step 1) or after committing 137 (step 2). Step 3
applies 138 in both runs. Each row contains the mode, step, committed
height, matched checkpoint, anchored checkpoint, minimum, queued
set (6 fallback, 7 candidate) and number of validator updates. The
fixture compares the complete requests and responses across the two
orders and checks the keys and powers before encoding the sets. The four
histories have eight observations and 28 altered controls. This fixture
uses synthetic staking state and a fixed ABCI request for the decision.
The separate devnet below advances after each commit.

The [six-node fixture](alignment/takeover.rs) starts at genesis with four
fallback keys. Four bonds each stake twice the individual minimum before 128. Two bonds reuse fallback keys. At 127 all four bonds occupy seats,
but the stored candidate is still empty. The full store at 128 makes the
four bonds visible. CometBFT must apply six updates for 130. Two keys
leave, two enter and the two shared keys change power. A comparison of
member counts alone would miss all three effects.

The test holds all six nodes at 136 on checkpoint 124, then advances
one checkpoint at a time through 128. Checkpoints 125 and 126 each carry
a threshold in the same Anvil block. The initial threshold is seven
individual minima. The new values are equality with the full stake (8)
and the maximum uint256 sentinel (encoded as 9). Equality keeps the
candidate usable. The sentinel forces fallback. Apply each change at
the first block whose anchor proves it, following
[COMM-4.3-3a, 8b, 13 and 19](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L194-L218).

| Mode | Threshold at 137 | Threshold at 138 | Signs 138 | Signs 139 | Signs 140 |
| ---- | ---------------- | ---------------- | --------- | --------- | --------- |
| 27   | Maximum          | Equal            | Candidate | Fallback  | Candidate |
| 28   | Equal            | Maximum          | Candidate | Candidate | Fallback  |

[TakeoverTrace](alignment/TakeoverTrace.tla) samples every committed
height from 127 through 140. Each row has the block height, snapshot
height, total stake,
threshold, sets for H, H+1 and H+2, update count, checkpoint height,
generation start and last full store. The generation starts at zero.
Checkpoint 123 is an ordinary parent of 124. At 127 the last full store
is still 1. At 128 it becomes 128. The test checks all 258 snapshot words
and the packed last full store height against the canonical EL block hash.
The test reads H and H+1 from CometBFT and checks H+2 in the saved ABCI
state against the validator updates. It compares actual keys and powers
before encoding fallback as 1 and candidate as 2. For each observed
height it checks app state, EL and Comet block identities, updates and
a strict quorum of distinct signers on each node. Both groups have equal
power within the group. The model normalizes each fallback member to
one unit and each candidate member to two. The Rust test computes the
actual candidate power from the contract parameters.

TLC supplies only the two threshold values for each forward run. Two
fresh networks use schedules defined in Rust for the reverse checks.
In both, stop validator 2 at 138 while checkpoint 126 is fixed. Its key
belongs to both sets with different voting powers. Leave CometBFT and
EL data intact, retain only ABCI state 126 on that node and restart it.
The handshake must reproduce each app state at 127–138, including
the decision from the existing full store at 128 and the distinct
signer decisions at 137 and 138. CometBFT keeps its validator history.
Compare the retained states, Comet block IDs and EL hashes to the
pre-stop history and a live peer. Block 125 selected the signing set
for 127. The live run checks that decision before pruning. On the
restored node, check that app state 125 is absent and compare the
signing set for 127 to the exact fallback keys and powers and to
each peer.

Each native network emits 26 rows. The driver compares all 11 fields
at 127–138 before and after replay, then gives TLC the 12 rebuilt
rows followed by 139 and 140. Either a missing height or a difference
in any field fails the run. The model checks the committed history.
The completed restart is a stutter in this projection. Rust reads the
rebuilt states from disk after the handshake, so the comparison does
not establish the order of intermediate writes.

Three of the four members can form a quorum without the restored key.
As an additional client check, a peer must see its block precommit
in a canonical commit for a height in 139–144. The test waits until
the successor is committed before reading the commit. It releases
additional blocks only as needed. Heights beyond 140 are outside the
TLC comparison. A missing vote in this finite window fails the fixture
without establishing a protocol liveness failure.

The model starts at a committed prefix at 127 and assumes a ready
fallback list, successful block-start calls and stable stakes. Its
checkpoint history before the first pause is abstract. The first nine
rows use zero for the unobserved checkpoint. From 136 on, all six nodes
must reach the checkpoint limit and at least one proposer must report
backpressure. A finite pause establishes the sampled states only. The
test harness uses one-block anchors and plants L1 values directly.
Neither proof verification nor arbitrary vote delivery is covered.

#### Which votes count across a delayed return?

```sh
python3 alignment/handover_delay.py "$TLA2TOOLS_JAR" --traces
```

[HandoverDelayTrace](alignment/HandoverDelayTrace.tla) extends the
`StakeSwitch` return path through the successor at 144. A change in
minimum stake at 137 and its reversal at 138 put candidates at 138,
fallback keys at 139 and candidates again at 140. Stop one validator
after 137. Its key belongs to both sets (node 3) or only the candidate
set (node 5). In either case the offline power is strictly below one
third of the signing power. A missing candidate-only key at 139 must
leave its miss bit clear.

[The six-node test](alignment/handover_delay.rs) restarts node 3 after
139 or 140 and node 5 after 140. A separate Rust pass repeats those
inputs and adds a restart after 138 for node 3. The stopped app stays
at 137 until restart. Check its next signing set and app state against
a peer before moving the checkpoint. After 144, compare the signing,
next and queued sets, weights and updates at 137–143. Read each
canonical commit and the successor's last commit on both nodes.
Check the miss bitmap and counter against the corresponding seat.

TLC allows every post-restart sequence of participation bits, including
continued absence. Each observed sequence selects one of 64 histories.
The comparison also requires a confirmed pre-stop vote and a confirmed
candidate vote after return by 143. The first such vote can arrive
later than restart. The test pauses processes and controls checkpoints
as in the local devnet above. It does not schedule individual packets
or establish a bound on how soon a validator will vote.

**Read two client histories.** In the `--traces` output, use the rows
where `node` is 3 and `restart` is 138. This key missed 138 and has voting power
in the fallback set at 139. These two outcomes occurred in separate
runs of [the same revision](COVERAGE.md#which-revisions-do-these-results-cover)
(`af50798bf4`). Each run confirmed the vote for 140 in block 141.

| Vote for 139 in block 140 | `signed` at 139 | `bit` at 139 | `count` at 139 | `first` at 139 | `first` at 140 |
| ------------------------- | --------------: | -----------: | -------------: | -------------: | -------------: |
| Present                   |               1 |            0 |              0 |            139 |            139 |
| Absent                    |               0 |            1 |              2 |              0 |            140 |

Follow [`confirmed`](alignment/handover_delay.rs) to the successor's
last commit. [`flags`](alignment/handover_delay.py) uses the observed
votes after restart to select a model path.
[`ObserveVote`](alignment/HandoverDelayTrace.tla) computes the miss bit,
consecutive miss count and first confirmed height on that path. A zero
in `first` means no return vote has yet been confirmed. A single run
samples one path, so compare the fields within that run.

#### Which signed votes reach the successor?

Use the six-node setup from the preceding comparison. Keep every node
online. At H = 138 a candidate leaves as fallback takes over. At H = 139
a fallback key leaves as the candidates return.

```sh
python3 alignment/delivery.py "$TLA2TOOLS_JAR" --traces
```

A [test reactor](alignment/testdata/delivery.go) in a temporary copy of
the launcher checks a departing key's signed non-nil precommit at the
receiving peers. Run each key once with immediate relay (`direct = 1`)
and once with the original envelope held until the successor commits.
The sender supplies one quarter of signing power. The other three votes
suffice. Both committees have equal weights within the committee.

| Stage | What to compare in [the client](alignment/delivery.rs)                            |
| ----: | --------------------------------------------------------------------------------- |
|     1 | The vote for H has reached a receiving peer. The RPC commit is still provisional. |
|     2 | At H+1 compare the canonical commit on two nodes with the successor's LastCommit. |
|     3 | Release the delayed envelopes and read the same commit and EL state again.        |
|     4 | At H+2 read the saved bitmap for H+1 and the departing key's current counter.     |

`released` records handoff to the reactor. `counted` records inclusion
in the canonical commit. `ballot` and `charged` use bit i for test key i.
The client checks the original EL seat bits before translating them.
Shared keys 2 and 3 still hold seats in fallback. A departing candidate
that missed has `live = 1` at stages 2 and 3. Its counter resets at
stage 4 because it was outside the H+1 roster. The departing fallback
key has no seat. Stage 1 uses zeroes for all four unconfirmed observations.

[DeliveryTrace](alignment/DeliveryTrace.tla) exports keys 4 and 0.
Rust independently chooses keys 5 and 1. The model permits any three or
four signers under prompt relay. Under delay only the other three can
appear in the commit. For each driven run the successor's signer set alone
selects one of the 12 exported histories. The model derives the seat
bits and applies [Charge](Bond.tla). Rust reads each seat's actual counts
before and after H+1. At least one prompt run in each direction must
include the exiting key. This checks one handover vote per run and
leaves multi-round scheduling open.

**Read one paired run.** At the [default revision](COVERAGE.md#which-revisions-do-these-results-cover)
the departing candidate at node 5 signed for 138 in both runs. In the
delayed run, block 139 had voters 2, 3 and 4 (`ballot = 28`). The EL
charged node 5's seat (`charged = 32` after normalization). Releasing the held
envelope left block 139 unchanged. In block 140 the live count for 5
was zero. With prompt relay, 139 included all four (`ballot = 60`)
and charged no one. Look at the canonical voter mask before inferring
participation from `signed` or `released`.

#### Exit and reuse a seat across two full stores

Use the same Docker prerequisites. The two TLC commands check the shared
model without Docker. The third runs six disposable networks.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario SeatTurnover --traces
python3 check.py "$TLA2TOOLS_JAR" --scenario SeatRefresh --traces
python3 alignment/devnet.py "$TLA2TOOLS_JAR" --turnover --traces
```

Start with the four bonds above and hold the minimum total stake at seven
units. One owner exits, approves a transfer the next block and registers
a new key two blocks after exit. The new bond has the same stake as the
old one. It takes the vacated seat with a new bond ID. An ordinary token
transfer funds the replacement while the original stake remains locked.

The [live seat](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L150-L158)
changes in the transaction's block. The [full store](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L182-L185)
runs before those transactions. The [decision at H](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L194-L213)
sets the signers at H+2. Read the middle row first. At the end of 256
the replacement is live and total stake is eight. The store saw a vacancy
and only six units. Fallback signs from 258 through 385.

| Exit | Register | Stored at 256 | Updates at 256 | Signs 258–385 | Updates at 384 | Signs 386   |
| ---- | -------- | ------------- | -------------- | ------------- | -------------- | ----------- |
| 253  | 255      | Replacement   | 2              | Replacement   | 0              | Replacement |
| 254  | 256      | Vacant        | 6              | Fallback      | 5              | Replacement |
| 256  | 258      | Original      | 0              | Original      | 2              | Replacement |

The original committee signs through 257 in every run. A replacement
changes two keys while preserving the total. Fallback and the replacement
committee share three keys. At 384 the middle schedule removes one key,
adds one and changes the power of those three.
Follow [onBlockStart](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L337-L353)
for the snapshot, [FinalizeBlock](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L76-L95)
for the previously queued set and [validator_updates](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/etna-core/src/committee.rs#L108-L135)
for the per-key difference.

[TakeoverTrace](alignment/TakeoverTrace.tla) samples 252–260 and 380–388
at the unsettled limit. For each height read the exit height (zero before
exit), live seat and total, snapshot height, last full store, stored seat
and total, sets for H, H+1 and H+2, update count and anchored checkpoint.
Zero denotes a vacancy, 1 the original, 2 the replacement and 3 fallback.
The projection derives these tags from the actual [model rosters](RosterPower.tla).
Model key `i+1` corresponds to devnet key `i`. For example, the replacement
must have keys 2 through 5 at normalized power two. Substituting key 1
for key 2 preserves the total and both update counts but fails this check.
The [Rust test](alignment/turnover.rs) checks bond records, seat lookups,
the occupancy bitmap and raw snapshot at the canonical EL block hash.
It compares keys and voting powers before encoding the sets. All six
nodes must agree on the blocks, app states, signing sets and updates.
Each commit needs more than two thirds of the equal-power members.
The test also requires a precommit by the original key after exit and
one by the replacement in the candidate committee after it takes effect.
The replacement key also belongs to fallback, where its vote does not
count toward that observation.

TLC drives only the exit height. Three fresh networks use Rust schedules
for the reverse direction. Each network spans both windows. While the
test lander advances, the fixture collects node 0's 119 intervening
states before pruning. For each height it checks all
258 snapshot words, the last full store and the occupied seats against
canonical EL history. This also checks snapshot height under fallback,
when the signer decision omits it. CometBFT must keep the same signing
set and emit no validator updates.

TLC checks two bounded windows starting at 243 and 371. The latter
derives its starting snapshot by replaying the exit, registration and
full store. The driver joins the two histories by exit height. The
`--turnover` command also runs `QuietStores` in
[TakeoverTrace.cfg](alignment/TakeoverTrace.cfg). Starting at the first
window's tip at 260, it checks `AdvancePost` at each height through 379.
Only the snapshot height may change. A stale height fails this check
even if the next block restores it. The state at 371 must match the
second window's initial snapshot.

The model assumes no other stake changes, successful block-start calls,
a ready fallback list and one generation. It does not explore interleavings
in the gap, penalties, withdrawal or proof verification.

#### Replay the replacement node's decisions

The three native runs of `--turnover` restart node 1 twice. Its key
belongs to the replacement committee and the fallback list. At 260 it
can therefore be a candidate, a fallback signer or outside the current
committee. At 384 all three runs have selected it as a candidate for 386.
Height 385 still uses the decision from 383.

| Stop | Keep ABCI state at | Rebuild | Compare before and after restart |
| ---- | ------------------ | ------- | -------------------------------- |
| 260  | 248                | 249–260 | 252–260                          |
| 384  | 372                | 373–384 | 380–384                          |

At each stop, pause landings and leave the other five nodes online.
Keep node 1's EL and CometBFT history. Roll its ABCI store back to the
checkpoint and restart it. The [replay check](alignment/takeover.rs)
compares every retained app state and block hash with the pre-stop
history and a live peer. The test then reads the rebuilt decisions and
raw snapshot on node 1. After the second restart, at least one canonical
commit at 386–388 must include node 1's candidate precommit.

The [CometBFT commit RPC](https://github.com/cometbft/cometbft/blob/v0.40.1/rpc/core/blocks.go#L153-L175)
returns the local commit at the tip. To check individual votes by the
old and new keys, the fixture reads each commit from a live peer only
after the successor has committed. If the replacement misses 386 and
387, the fixture releases 389 to confirm the commit at 388. That extra
height is outside the TLC comparison.

Each native network emits 32 rows. The [driver](alignment/devnet.py)
checks all 13 fields of the 14 repeated observations before passing
the 18 rows from the restored node to TLC. A completed replay is a
stutter in the committed history. This comparison does not model
the order of writes inside the handshake.

#### Follow a missing vote from the parent to the signing set

Run the first two commands with TLC alone. The third uses the local
devnet prerequisites above. The last uses Forge and the protocol
dependencies described [below](#compare-settlement-and-recovery-with-solidity).

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario MissRelease --traces
python3 check.py "$TLA2TOOLS_JAR" --scenario MissReturn --traces
python3 alignment/devnet.py "$TLA2TOOLS_JAR" --penalty --traces
python3 alignment/bond.py "$TLA2TOOLS_JAR" --traces
```

Track three values separately. A missing precommit at H refers to the
set that signed H. The system call at H+1 counts that miss only if the
key has a seat in H's post-state. A full store at H+1 sees any resulting
charge and release before user transactions. Its decision first signs
H+3. See [CONS-3.4-7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L112)
and [STAKE-4.2-5 through 7](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L183-L185).

On the six-node devnet, start with four seats at twice the minimum
stake each. The minimum total is seven such units. Stop node 5 (model
key 6) at one of two committed heights. The unavailable weight stays
strictly below one third. Every ten consecutive misses deduct 10% of
the remaining stake. The thirtieth also releases the seat without
setting an exit. One unit in this table is `minStake`.

| Stop after | First count | First and second charges | Third charge and release | Stored total at 256 | Signing set at 258            |
| ---------- | ----------- | ------------------------ | ------------------------ | ------------------- | ----------------------------- |
| 225        | 227         | 236, 246                 | 256                      | 6                   | Fallback                      |
| 226        | 228         | 237, 247                 | 257                      | 7.62                | Candidate with node 5 at 1.62 |

In the first run node 5 still belongs to the signing set at 257, but
the released seat gives it no bit at 258. In the second run the reduced
weight remains in the signing set after release. Restart node 5 at 260,
approve at 269 and add 0.042 at 270 to the remaining 1.458. The bond
retakes its seat immediately. Both runs first store the new total of
7.5 at 384 and use the new weight of 1.5 at 386.

[Misses](Misses.tla) advances the bond from 224. The two temporal
checks explore 243–260 and 371–388. [PenaltyTrace](alignment/PenaltyTrace.tla)
rebuilds the committed prefix with the same rotation rules. Its 45 rows
include the entire first trace (225–260), both transactions and 380–386.
The driver requires identical prefixes for the same stop. The output
uses thousandths of `minStake` for stake and candidate power. Zero
signer power denotes the complete fallback group, which excludes node 5.
The comparison covers the penalties and signing sets. TLC advances
checkpoints one height at a time at the unsettled limit. The devnet can
land several heights together between pauses, so the trace omits the
intermediate L1 checkpoint schedule.

The [Rust fixture](alignment/penalty.rs) takes only the stop height
from TLC. Two fresh networks choose the stops in Rust for reverse replay.
Before stopping the selected node, the fixture checks its miss counter
at each committed height from 224 through the stop. A late precommit
can leave a nonzero counter even while the node is online. The next
vote can [reset it](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L523-L542)
before the stop. If the initial history contains a miss, rerun the
comparison to obtain the clean prefix these schedules require.

At every height 225–388 the fixture checks the parent's canonical commit,
looks up absent keys at the parent EL hash, reconstructs the entire bitmap
and checks the live bond, counter, snapshot words, signing sets and
validator updates. Quorum requires distinct keys with strictly more than
two thirds of the power. A successor block must confirm a precommit by
node 5 at 386–388. TLC abstracts delivery order, the time to catch up
and any additional outages. The model assumes successful system calls
and an available seat at top-up.

#### Can delaying one vote change the next signing set?

```sh
python3 alignment/charge.py "$TLA2TOOLS_JAR" --traces
```

Keep the outage fixed. The selected validator signs 226 and then
stops at 226 in **both** runs. Change when its peers receive the
precommit. The [relay](alignment/testdata/delivery.go) in each
temporary launcher either forwards it promptly or holds it until
227 is committed. The [observer](alignment/charge.rs) checks the
signed block and round. Two other nodes must agree on the full
`LastCommit` in 227, both before and after releasing any held vote.
A relay receipt alone cannot establish inclusion.

| Vote for 226 in block 227 | First miss | Release | Total stored at 256 | Set signing 258 |
| ------------------------- | ---------: | ------: | ------------------: | --------------- |
| Absent                    |        227 |     256 |                   6 | Fallback        |
| Counted                   |        228 |     257 |                7.62 | Candidate       |

The difference lasts beyond the release. In the second row, the
snapshot at 256 still gives the key 1.62 units, even after it loses
its seat at 257. After restart at 260 and top-up at 270, both paths
store 7.5 at 384 and use 1.5 for that key at 386. At least one vote
by the returning validator at 386–388 must appear in its successor.

[ChargeTrace](alignment/ChargeTrace.tla) uses 225 or 226 as the last
height **counted** for the penalty calculation. The actual stop stays
at 226. TLC drives node 4 and Rust chooses node 5. Each stands for
the same model key 6. They have equal initial stake and neither belongs
to fallback. The [runner](alignment/charge.py) accepts a prompt relay
that misses the commit, but at least one of the two prompt runs must
count. A held vote must always miss.

For each network, compare the 45 penalty rows above plus a second
read at 227. Rust checks each intervening height from 225 through
388 against the committed state. The shared model prefix checks
the intervening transitions through 371. The comparison assumes the
other seats keep their weight, system calls succeed and a seat is
available at top-up. It does not measure a network delay threshold.

#### Compare two seated keys at the first handover

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario MissEligibility --traces
python3 alignment/devnet.py "$TLA2TOOLS_JAR" --eligibility --traces
```

Keep the same four bonds and threshold. This time stop one node after
117 and restart it at 132. Both keys already have live seats. Only node
3 belongs to fallback. The first candidate store after registration
happens at 128, and its members first sign at 130.

| Offline node | First missed vote | First count | Count at 128 | Stored total at 128 | Count at 130 | Count at 131 | Count at 133 |
| ------------ | ----------------- | ----------- | ------------ | ------------------- | ------------ | ------------ | ------------ |
| 3            | 118               | 119         | 10           | 7.8                 | 12           | 13           | 15           |
| 5            | 130               | 131         | 0            | 8                   | 0            | 1            | 3            |

Node 3's tenth miss reduces its stake before the store. Its count
continues across the change of committee. Node 5 misses its first
candidate vote at 130. The block at 130 still counts the fallback
votes for 129.

Reaching 132 and knowing the next signing set does not guarantee that
the next commit includes the key. In a local run, node 3 voted nil at 133. The block at 134 recorded miss 16. Its own commit included node 3,
so the count cleared at 135. Under CONS-3.4-7a an absent vote has the
same effect as a nil vote.

For each key, TLC explores all 128 sequences of included and missing
votes for 133–139. A continuous run can charge node 3 again at 138 or
node 5 for the first time at 140. Both charges change the live balance
while the stored candidate and its signing power stay fixed. The model
allows the whole window to pass without a return. The devnet check
requires at least one precommit confirmed by a successor in this
window to demonstrate recovery. The protocol sets no such deadline here.

The same [projection](alignment/PenaltyTrace.tla) prefixes each row
with the offline node index. A group value of zero denotes fallback
even when the tracked key signs in it. TLC builds the prefix from 116,
then explores 127–140. The driver compares every height from 117
through 140 in both directions. It supplies only the offline node to
two networks. The seven flags observed in the successor blocks select
one precomputed prediction per key. Rust checks the full bitmap against
the parent state. The projection compares the tracked seat's bit and
count alongside every other field in the prediction. Two fresh networks
choose their offline nodes in Rust for reverse replay. TLC must accept
both complete histories and reject 52 altered ones.

#### Check rounding and transaction order against EtnaStaking

[BondTrace](alignment/BondTrace.tla) projects the shared
[ApplyBond](Bond.tla) onto a single seat. Supply the bit directly to
[onBlockStart](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L338).
The [Solidity fixture](alignment/BondTrace.t.sol) observes the live
mapping, token balances including the slash sink, counters, seat and
stored candidate. Read the stake amounts here in token base units.

- Modes 1–7 use short limits. They cover interrupted streaks, charges
  coinciding with release, an empty seat, a split top-up and a deduction
  rounded up by one. At 128, modes 3 and 4 both end at the minimum.
  In mode 3 the charge releases the seat before the store and a later
  transaction retakes it. Only mode 4 keeps the seat in the snapshot.
- Mode 8 keeps the contract test base's limits of 3,600 and 10,800.
  Starting after 121, it calls the contract at every height through
  11,008 and samples 16 endpoints. The third charge at 10,921 releases
  the seat. The next full store at 11,008 records the vacancy. The driver
  raises the gas budget only for this isolated Forge suite because all
  10,887 calls share one test transaction. It measures no per-block gas.

For mode 8 read the live balance and the last full store separately.
At 3,721, 7,321 and 10,921 the model checks the balance against
1,800,000,000, 1,620,000,000 and 1,458,000,000 independently of the
recurrence that computes the charge. At 10,921 the live seat is
vacant but the store from 10,880 still records 1,620,000,000.
The [rule checks](alignment/sensitivity.py) also try ignoring the
misses, keeping the released balance in the next store and releasing
one block late. All three changes must fail `Accounting`.

The model supplies only interval ends, bits and deposits. It checks that
each interval has a constant bit and no deposit before its endpoint.
The reverse run schedules the calls in Solidity. TLC compares 79 samples
and rejects 112 histories with an altered field or a missing or repeated
sample at a boundary. Check the deployment separately for its configured limits.

#### What still runs when staking is paused?

The [revision comparison](COVERAGE.md#which-rules-changed-since-the-pin)
tracks the change to MODEL-1-3. At `02cb586939` it explicitly includes
`EtnaStaking`. Run the [bond](alignment/bond.py) and
[withdrawal](alignment/withdrawal.py) comparisons as usual. For each
direction Forge repeats the same inputs with the proxy owner calling
`pause()` before registration. Each observation reads `staking.paused()`
from the proxy. The driver checks that flag against the requested run
and compares every other field in order, including failed calls.
Both runs must produce the same histories. Count each schedule once.

In the withdrawal fixture, the controller already owns the proxy.
The fixture uses that address for the initial pause without spending a
message ID. The L2 Bridge and SignalService start unpaused, as required
for governance delivery under RECOV-8-25 at `02cb586939`.
The fixture assumes L1 authorization and signal verification. The
[L1 comparison](alignment/lander_reorg.py) pauses different proxies.

#### Compete for a released seat

```sh
python3 alignment/seat_race.py "$TLA2TOOLS_JAR" --traces
```

[SeatRaceTrace](alignment/SeatRaceTrace.tla) uses the same
[block-start transition](Bond.tla) and adds two competing transactions
under [STAKE-4.1-14a and 14c](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L152-L153).
Use four seats and four equal fallback keys. A, the fourth key, misses
five parent votes. Its third miss costs 0.2 units and releases seat 3
without an exit. A offers a 0.2 top-up. B offers a new bond of 3 units.
The first transaction takes seat 3. The other must revert with
`NoEmptySeat`, leaving its funds and the next bond id unchanged.

| Release | First transaction | Seat 3 stored at 128 | Stored total | A's next two miss bitmaps |
| ------- | ----------------- | -------------------- | ------------ | ------------------------- |
| 127     | A                 | A                    | 8            | 8, 8                      |
| 127     | B                 | B                    | 9            | 0, 2                      |
| 128     | A                 | Empty                | 6            | 8, 8                      |
| 128     | B                 | Empty                | 6            | 0, 2                      |

In the next block two other bonds exit, freeing 2 then 1. The losing
transaction retries and takes 1. If B won, the first bitmap is zero
because A had no seat in the parent. The second sets bit 1. B never
inherits A's count. If the release happens at 128 the full store
precedes both claims. Read amounts in the trace as thousandths of
`vp_unit`. The limit of three misses keeps this example short.

The [driver](alignment/seat_race.py) stages both packages at one
revision. [Rust](alignment/seat_race.rs) calls `etna-core` with the
parent's packed seat word and the vote flags. [Forge](alignment/SeatRaceTrace.t.sol)
receives only the action schedule and those bitmaps. In reverse,
Solidity chooses the actions and builds the bitmaps from live storage.
Rust rechecks them from the preceding rows. TLC must accept all 36
rows and reject 112 altered histories. This projection assumes the
fallback signers and the order of transactions. It does not run a
network or establish which transaction a proposer will order first.

#### Retry after the penalty transfer reverts

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario MissRetry --traces
python3 alignment/retry.py "$TLA2TOOLS_JAR" --traces
```

Use the same four candidate roles, relative stakes and 10/30 limits as in
MissRelease. At 255 the tracked bond has missed 29 votes, paid 0.38
and kept 1.62. At 256 the next miss would charge another 0.162,
release the seat and store the three remaining keys. Make the token
transfer revert at the end of that system call.

Under [CONS-3.2-13](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L89)
the block can still advance. All staking writes roll back. The stored
total is still 8, above the threshold of 7, but the snapshot height
is 255. Fallback therefore signs 258. Each new call counts the vote
from its own parent. It does not replay the vote that led to the
failed payment.

| Mode | Failed calls | First successful call | Parent vote at that call | New stored total | Signs 258, 259, 260 |
| ---- | ------------ | --------------------- | ------------------------ | ---------------- | ------------------- |
| 41   | 256          | 257                   | Missing                  | 6                | F, F, F             |
| 42   | 256          | 257                   | Included                 | 7.62             | F, C, C             |
| 43   | 256, 257     | 258                   | Missing                  | 6                | F, F, F             |
| 44   | 256, 257     | 258                   | Included                 | 7.62             | F, F, C             |

F denotes the four fallback keys. C denotes the candidate with the
tracked key at 1.62. In mode 43 the first fallback block counts the
last candidate vote and releases the seat. In mode 44 the same
block clears the count without making another deduction.

The [Forge fixture](alignment/RetryTrace.t.sol) forces only the final
test-token transfer to revert. It checks the exact failed call, the
before and after storage and both balances. [Rust](alignment/snapshot.rs)
reads the 258 raw snapshot words at each height, makes the signing
decision and applies the validator updates to the following set.
The test checks each fallback key at power one independently of the
client's fallback set builder.
The [driver](alignment/retry.py) supplies only the mode, height, miss and
failure schedule. Solidity chooses these inputs independently for the
reverse run. [PenaltyTrace](alignment/PenaltyTrace.tla) compares 144
observations from 225 through 260 and rejects 100 altered histories.
This checks a possible call outcome with a test token. It does not
measure its likelihood or replay CometBFT.

#### When does a forfeiture change the signing set?

```sh
python3 alignment/forfeit.py "$TLA2TOOLS_JAR" --traces
```

A successful owner call releases the seat immediately. The signing set
changes later. The [system call](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L338-L352)
writes the full snapshot before user transactions. A release at 255
therefore affects the store at 256. A release in block 256 misses that
store. The client [chooses the signers for H+2](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/etna-core/src/committee.rs#L108-L133)
from the snapshot that H supplies.

[ForfeitTrace](alignment/ForfeitTrace.tla) uses [Bond](Bond.tla) for
the system call, deposit and deduction. It starts at 253 with a full
store from 128. Four seats contribute 200 voting units each. Three
remaining seats fall below the fixture's threshold of 700. The table
gives the first height at which the fallback set should sign.

| Mode | Calls after block start                         | Exit | Store without the seat | First fallback |
| ---- | ----------------------------------------------- | ---: | ---------------------: | -------------: |
| 45   | Forfeit at 255                                  |  255 |                    256 |            258 |
| 46   | Forfeit at 256                                  |  256 |                    384 |            386 |
| 47   | Forfeit at the deadline of 257                  |  257 |                    384 |            386 |
| 48   | Exit at 255, then forfeit at 256                |  255 |                    256 |            258 |
| 49   | Expired at 255, then fresh authorization at 256 |  256 |                    384 |            386 |
| 50   | Top up at 254, then forfeit at 255              |  255 |                    256 |            258 |
| 51   | Payment fails at 255, retry at 256              |  256 |                    384 |            386 |
| 52   | Payment fails at 254, retry at 255              |  255 |                    256 |            258 |

Each successful call is repeated in the next block. The fixture uses
two seconds per block from a fixed epoch, a 10% deduction and integer
rows in tenths of a voting unit. The top-up changes the deduction
from 200 to 250 in these rows. Modes 51 and 52 force only the final
token transfer to revert. The earlier system call remains effective.
The [owner transaction](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L299-L323)
must leave the seat, balance, exit and forfeiture flag intact on failure.

The [driver](alignment/forfeit.py) supplies only mode, height and action.
[Forge](alignment/ForfeitTrace.t.sol) executes every block from 128
and exports the 258 raw snapshot words at every height from 254 through 386. [Rust](alignment/snapshot.rs) decodes the words, calls `decide`
and checks the validator updates. The fixture advances the queue of
signing sets. The reverse run uses the same eight schedules defined
separately in Solidity. TLC matches 1,064 observations and rejects 80
altered histories. This comparison covers selected
[§4.4 execution rules](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L223-L229)
for an issued, unwithdrawn bond. It assumes delivery to the L2 owner,
a fixed generation and no misses. L1 governance, real votes and a
later withdrawal are outside this comparison. The next experiment
starts with two exited bonds and follows both through L2 governance delivery.

#### Can a governance message arrive before or after withdrawal?

Use the [Forge prerequisites](#compare-settlement-and-recovery-with-solidity)
and run

```sh
python3 alignment/withdrawal.py "$TLA2TOOLS_JAR" --traces
```

[WithdrawalTrace](alignment/WithdrawalTrace.tla) starts with two bonds
that requested exit at height 110. Both keep their original withdrawal
height `m = 110 + 302529`. Two authorized L1 messages cite the same
incident. Controller execution 1 targets bond 1 and execution 2 targets
bond 0. Both authorizations are valid through the timestamp of m.

The [Forge fixture](alignment/WithdrawalTrace.t.sol) deploys the L2
[Bridge](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/shared/bridge/Bridge.sol#L315-L380),
[DelegateController](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/governance/DelegateController.sol#L37-L49)
and [EtnaStaking](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L240-L257)
behind proxies. The signal fixture assumes authentication. The test
jumps over the idle withdrawal interval and samples every call around m.
It does not execute an L1 vote, verify a signal proof or simulate each
intervening block.

**Read the second message and bond 0 together.** At m−1 withdrawal is
too early. If message 2 arrives first, the controller is still waiting
for message 1. The bridge records `RETRIABLE` and the controller stays
at zero. After message 1 succeeds, order within m matters.

| Modes (10%, 100%) | Delivery and withdrawal order                     | Message 2 | Last execution | Withdrawal in tenths |
| ----------------- | ------------------------------------------------- | --------- | -------------: | -------------------- |
| 1, 5              | Deliver 1 before m, then 2 at m, then withdraw    | DONE      |              2 | 9 or 0               |
| 2, 6              | Deliver 2 before 1, retry 2 at m, then withdraw   | DONE      |              2 | 9 or 0               |
| 3, 7              | Deliver 2 before 1, withdraw at m, then retry 2   | RETRIABLE |              1 | 10                   |
| 4, 8              | Deliver 2 before 1, retry 2 at m+1, then withdraw | RETRIABLE |              1 | 10                   |

A [nonfinal retry](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/shared/bridge/Bridge.sol#L428-L465)
that fails reverts the controller increment and preserves the bridge
status. The marker alone gives no guarantee that the underlying action
can still succeed. Once the bond has been withdrawn or the deadline
has passed, the [forfeiture preconditions](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L299-L323)
no longer hold. A successful forfeiture keeps its flag through withdrawal.
In modes 5 and 6 a third party closes the zero-balance bond.

The [driver](alignment/withdrawal.py) passes only mode, step, time slot
and action in modes 1, 4, 6 and 7. Solidity chooses the other four modes.
Each step checks both message statuses, controller sequence, flags,
balances, owner and exit. Forge additionally checks the retained keys
and token balances. The fixture uses exactly divisible stakes,
nonzero ordered execution IDs and nonfinal retries. DAO batch and
voting power assessments under STAKE-4.1-40a and a recovery that
discards the execution are outside this run.

#### Which bond ID survives recovery?

Run the [registration comparison](alignment/registration.py) with the
same Forge dependencies.

```sh
python3 alignment/registration.py "$TLA2TOOLS_JAR" --traces
```

Four bonds already exist. Key 5 registers for ID 4 either at checkpoint
100 or at 101. Assume the DAO has checked the key and ID at a landing
covering that registration. At 102 the staking owner forfeits 10% or
100% of bond 4. The [fixture](alignment/RegistrationTrace.t.sol)
restores the snapshot at 100, including the token balances. This
discards the payment, exit and forfeiture flag in all four histories.
It discards the registration only if it occurred at 101.

| Registration | First block of the new generation at 101                                                                                  | Key 6 registers later in that block |
| ------------ | ------------------------------------------------------------------------------------------------------------------------- | ----------------------------------- |
| At 100       | ID 4 still belongs to key 5. The authorization succeeds exactly at its deadline and frees the seat.                       | ID 5                                |
| At 101       | Assume the covering landing was voided and the authorization expired before the recovery timestamp. There is no delivery. | ID 4                                |

These are raw IDs. The [model](alignment/RegistrationTrace.tla) uses
ID plus one for a key lookup and for the holder of seat 4, reserving
zero for absence. At the final step check the identity, flag, exit,
principal, sink balance and escrow together. A new holder of ID 4
starts with the full stake and a clear flag. The original holder in
the retained case keeps the flag even after a full deduction.

TLC supplies modes 1 and 4. Solidity schedules modes 2 and 3. Each
direction checks 12 observations and the reverse comparison rejects
204 changed histories. These runs use a local snapshot and direct
owner calls. The landing rollback, DAO eligibility and waiting rule
under RECOV-8-34, and delivery through the Bridge remain assumptions.
An expired authorization is sufficient for the discarded case.
The fixture does not establish when the DAO learns it can proceed.

#### Recover just before, at or after a full store

Use TLC, Forge, the pinned Rust test workspace and the Go toolchain
and module cache for the Etna launcher and CometBFT v0.40.1.

```sh
python3 alignment/generation.py "$TLA2TOOLS_JAR" --traces
```

Start with four seats. Three hold 2.5 units each. The fourth enters
block `c` with 2 units and one miss. The system call records a second
miss. A third would charge a fee and release the seat. The owner then
adds 1 unit, so the checkpoint at `c` includes 3 units. In `c+1` the
owner adds another 0.5, again after the system call.

The generation starts at `c+1`. Its empty LastCommit means a zero
bitmap, so the call clears the streak and keeps the seat. It also
stores the 3 units already present. A generation change leaves the
absolute store schedule intact. See [CONS-3.4-7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L112)
and [STAKE-4.2-7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L185).

| Checkpoint | First new block | Anchored minimum after `c` | Full stores after `c` through 132 | Stored total at 132 | Fourth key's power at `c+3` and `c+4` |
| ---------- | --------------- | -------------------------- | --------------------------------- | ------------------- | ------------------------------------- |
| 126        | 127             | 7                          | 127, 128                          | 11                  | 300, 350                              |
| 127        | 128             | 10.5                       | 128                               | 10.5                | 300, 300                              |
| 128        | 129             | 7                          | 129                               | 10.5                | 300, 300                              |
| 127        | 128             | 10.501                     | 128                               | 10.5                | absent from both sets                 |

Both initial blocks use two generation keys at power one. One also
belongs to the candidate. In the first three cases the first update
changes that key's power, removes one key and adds three. The first
candidate block at `c+3`
has a nil or absent vote from the fourth key. The remaining 750 of
1,050 power exceeds two thirds. At `c+4` the parent vote starts a
new count of one, even if the current power has already risen to 350.

At `c=127` the fallback list changes from keys {1, 2} to {2, 6}
at recovery. The latest L1 block has {1, 2} again. Under
[COMM-4.3-9](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L212),
the recovery record still selects {2, 6} at 128 and 129. Tags 1 and 2
identify the two lists. The Go driver checks each public key and power
before emitting a tag. A candidate's tag gives the fourth key's power.

The two runs at 127 share the same EL and Comet checkpoint hashes.
Only the anchored minimum changes for the new generation. Block 128
stores 10.5 before the top-up raises live stake to 11.
[COMM-4.3-3 and 3a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L195-L196)
make the stored total decisive. Equality admits the candidate at 130.
With a minimum of 10.501, block 128 instead queues {1, 2} for 130.
It removes key 6, adds key 1 and keeps key 2 at power one. The fourth
key has no vote to cast at 130 and accrues no miss at 131.

[GenerationTrace](alignment/GenerationTrace.tla) exercises the shared
[bond and snapshot transitions](Bond.tla). For each case the
[CometBFT test](alignment/testdata/generation_test.go) runs two genesis handshakes
from the files published by
[App::open](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L176-L203)
and applies blocks from 121 through 132. Generation zero commits `c`
with bitmap 8. Its actual EL and Comet block hashes identify the
retained landing. The new generation starts from that EL header
and a fresh Comet store. At both starts Comet has no previous commit.
The app checks its own finalized checkpoint. Withholding the Inbox
fork time keeps trust closed. Supplying it lets both apps verify the
target, including the older generation's Comet hash at recovery.
The driver checks the recovery record against the previous execution
and the L1 fixture at startup, after FinalizeBlock and after Commit.

[Forge](alignment/GenerationTrace.t.sol) exports the snapshot, mapping
slot and value. [ABCI](alignment/generation.rs) checks live lookups
against the parent hash and that exact slot. One app prepares and
accepts proposals. A second app goes straight to FinalizeBlock.
Both must agree on every validator update, AppHash and all state
fields except the [local list cache](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L672-L689).
Columns 18 and 19 check each cache separately. Column 20 gives the
anchored minimum in thousandths. Bit 1 means {1, 2} and bit 2 means
{2, 6}. At `c=127` the proposal path prefetches the current list
and keeps both (3). With a usable candidate the
cold path keeps only the recovery list (2). Below the minimum it
must fetch {1, 2} as well and retain both lists (3). Both apps reopen their
stores after committing `c+1`, verify the original genesis and stored
state, and acquire trust again before the next block.

#### One validator in both generations

Key 2 belongs to every signing set in the recovery replay. At the end
of the old generation it precommits block `c`, then prevotes for an
accepted proposal at `c+1`. That proposal stays undecided. The committed
head remains at `c`. The old process exits before a new process starts
with the same test key and signing directory, fresh Comet stores and
the new genesis. The launcher [selects a file by the full chain ID](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L307-L330).
The fixture initializes an empty signing file once per new chain.

The two processes exercise [the launcher's admission checks](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L209-L226)
before each genesis handshake. The driver passes two captured ABCI
`/status` replies to `keyMustWait` and queries the ready app over its
socket. Columns 21–23 contain the three results on each first block.
Other rows use 4 for no startup check.

| Trust phase | Evidence at the same committed height                          | Result   |
| ----------- | -------------------------------------------------------------- | -------- |
| acquiring   | No authenticated target yet                                    | 0, wait  |
| catching_up | Correct checkpoint and Comet hash, fork time still unavailable | 0, wait  |
| ready       | The same target passes the remaining checks                    | 1, admit |

The [shared history rule](SignHistory.tla) uses the last signature
for this chain. With no owner record in the new home, the previous
file's height would still require a wait. At `c+1`, the new file
starts empty. [FilePV](alignment/testdata/generation_test.go) records a prevote
in round zero at the same height and step as the old one, under the new
chain ID. It then records the precommit. The driver checks its bytes
against the vote in Comet's stored commit and checks that the old file
stays byte-for-byte unchanged. See [RECOV-8.2-1 through 6](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L500-L501).

Columns 24–26 give the active file's height before and after the row,
then the retained old file's height (zero before recovery). For example,
at `c=127` the last old row ends at signing height 128. The next two
rows show `0, 128, 128` and `128, 129, 128`.

The [driver](alignment/generation.py) compares 48 rows, including 20
recovered blocks, and rejects 190 altered histories. The model tracks
file heights and admission. Go checks the vote steps, bytes and commits.
Mock L1 supplies the landing and recovery record. The mock EL exposes
the results of a separate contract replay. Other voters sign synthetic
votes directly. This run omits the launcher's process supervision and
owner write, governance execution, live EL transactions and peer-to-peer
consensus.

#### Recovery with a live launcher and three peers

Run this optional comparison from `packages/formal/etna-tla` with the
[local devnet prerequisites](#repeat-the-checkpoint-sequence-on-a-local-devnet).
Cache the pinned [`LANDER_ANVIL_IMAGE` and `ALETHIA_RETH_IMAGE`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tests/entrypoint.sh#L117-L120).
This test starts four validators with separate ELs and one local L1.
Docker needs space for five simultaneous bridge networks per run.
The L1 deployment uses the pinned [lander bytecode](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/tests/bytecode.json).
To reproduce that fixture and the bindings, run
[`bash script/check_contract_artifacts.sh`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/script/check_contract_artifacts.sh)
from the pinned client checkout with the Foundry commit in the bytecode file.

```sh
python3 alignment/rejoin.py "$TLA2TOOLS_JAR" --traces
```

[RejoinTrace](alignment/RejoinTrace.tla) combines the
[signing history rule](SignHistory.tla), [quorum rule](RosterPower.tla)
and [Inbox counter transitions](RecoveryRules.tla). It runs separately
from the temporal scenarios. The [driver](alignment/rejoin.py)
passes each prefix and action pair once to the
[client test](alignment/rejoin.rs). Eight more networks use native
schedules. Their later cases advance at least five blocks, compared
with four for TLC. Each direction has 63 observations in eight histories.
The reverse check includes 1,126 altered histories. All sixteen runs
use the same observations.

After landing at `c`, the test stops generation 0 with an unsettled
suffix. The [recovery fixture](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/bin/client/tests/support/recovery/mod.rs#L237-L249)
calls the deployed Inbox as the test owner and advances Anvil. The new
chain uses fresh app and Comet stores, the same four keys and separate
signing files. For each recovered generation that produces a block, its first
block has no previous Comet ID or commit. Its time is the recovery
block's timestamp with zero nanoseconds, its EL parent is the landed block, and its anchor
reaches at least the recovery block. The test preserves the tracked
validator's old stores and signing file.
See [RECOV-8.4](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L511-L516).

In generation 1 the tracked validator stops with a prevote at `H`.
Only two voters are online while the fixture holds this round open.
Let `s = H−1`. The signing file survives in every case.

| Mode | Height of the pending vote | App and Comet stores | Result before quorum resumes                                                |
| ---- | -------------------------- | -------------------- | --------------------------------------------------------------------------- |
| 1    | `c+1`                      | Original             | Recover the prevote after WAL marker 0                                      |
| 2    | Later                      | Original             | Recover it after marker `s`                                                 |
| 3    | `c+1`                      | Fresh                | Trust `c` and wait without the key                                          |
| 4    | Later                      | Fresh                | Wait for landing at `s`, start at `s−2`, trust `s` and wait without the key |
| 5    | `c+1`                      | Next generation      | Recover again at `c` and replay the new vote after marker 0                 |
| 6    | Later                      | Next generation      | Land through `s`, recover there and replay the new vote after marker 0      |
| 7    | `c+1`                      | Next generation      | As in mode 5, with a nonce invalidation before recovery                     |
| 8    | Later                      | Next generation      | As in mode 6, with a nonce invalidation before recovery                     |

The [WAL reader](alignment/testdata/pending_vote.go) uses stock CometBFT
to decode a stopped, unrotated WAL. It compares the last local vote's
height, round, step, sign bytes and signature with the chain's FilePV
state. The [test](alignment/rejoin_vote.rs) compares its printable
vote with the live round before shutdown and again after replay.
It reads validators and votes together from `dump_consensus_state`.
Before the first commit the default [validator query height](https://github.com/cometbft/cometbft/blob/v0.40.1/rpc/core/env.go#L196-L205)
can be 1 even though the recovered chain starts at `c+1`.

Mode 4 separates two waits. A current-generation EL ahead of the
last landing [delays publication of the start](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L281-L305).
A lander using a peer's Comet RPC settles the prefix. The same app
process then publishes the root for [checkpoint bootstrap](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint/bootstrap.go#L35-L69).
In both fresh homes the app reports `ready` at `s`, yet
[the launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L209-L226)
has no record tying these stores to the last signature. The other
three validators decide `H`. The launcher restarts with the key.

**A known interruption between events 3 and 4**

In mode 3 a fresh Comet home has no saved state for this generation.
In one run at `c = 6`, the observer followed block 7 and the launcher
[restarted itself with the key](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L91-L104).
The next handshake reported `appHeight=7 storeHeight=7 stateHeight=0`.
The test sent no stop signal to the observer during this step.

The [key check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L209-L225)
uses the app's trusted head. Stock CometBFT calls [ABCI Commit before
saving its own state](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L353-L371).
When `initial_height` exceeds 1, a restart during that interval on the
first block causes the [v0.40.1 handshake](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L391-L398)
to panic. This is the first-block restart case tracked
in [#22547](https://github.com/taikoxyz/taiko-mono/issues/22547).

The rejoin model now tracks the app, block and saved consensus heights
through promotion. A blocked handshake ends that branch before event 4.
The live runner still requires successful rejoin and fails if the process
exits here. The [disk and launcher comparisons](#can-the-launcher-restart-before-cometbft-saves-state)
separately require evidence of the blocked outcome on v0.40.1.

**Two recoveries at the same undecided height**

In modes 5–8 the first generation's stopped validator has a prevote at
`H` but cannot decide it. The [fixture](alignment/rejoin_generation.rs)
keeps one peer running. It settles the committed prefix if needed,
so `s` is the checkpoint. Once that peer has authenticated the checkpoint,
modes 7–8 also call [invalidateRecoveryNonce](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L370-L379).
The peer must still hold the key and be ready. Its own trust target
must name an L1 block at or after the change. The test checks both
Inbox counters at that block.

In modes 6 and 8 only validators 0–2 produce the generation 1 prefix.
The fourth stays offline with its EL at generation 0. After settlement,
the [test setup](alignment/rejoin_prefix.rs) reads every prefix block
from peer 1, checks its generation and parent against the preceding
hash, and compares it with EL 0. Each commit with a successor must
contain exactly those three votes. The test applies missing blocks to
the stopped validators' isolated ELs through the Engine API. It can
replace a superseded generation 0 suffix. All four ELs must agree on
the settled hash before recovery. This prepares the local engines
explicitly. It does not exercise EL peer discovery or network sync.

The [Inbox checks](alignment/rejoin_record.rs) read the counters at
`R−1` and `R` for each recovery. They compare the fixed record against
the checkpoint, L1 block number and time, fallback keys and maximum
anchor age. The earlier records and the landing at the cut must
survive each governance call.

| After                 | Generation | Nonce  | Fixed start | Checkpoint |
| --------------------- | ---------- | ------ | ----------- | ---------- |
| First recovery        | 1          | 1      | `c`         | `c`        |
| Settle any prefix     | 1          | 1      | `c`         | `s`        |
| Optional invalidation | 1          | 2      | `c`         | `s`        |
| Second recovery       | 2          | 2 or 3 | `s`         | `s`        |

The old peer [detects supersession](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L192-L223).
The [test-only process observer](alignment/rejoin_exit.rs) waits on
both child handles without sending a stop signal. It requires the ABCI
process to exit with code 2 and name both generations in the finalized
L1 supersession message. Two callbacks can finish the launcher process.

| `launcher_stop` | Exit code | Evidence required from that process                                                                                                                                                                                                                                                                                                                                                          |
| --------------- | --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1               | 1         | [Etna's disconnect observer](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L81-L86) logged that the app closed its connection.                                                                                                                                                                     |
| 2               | 0         | The [Comet proxy](https://github.com/cometbft/cometbft/blob/v0.40.1/proxy/multi_app_conn.go#L129-L157) reported a lost connection, the [signal handler](https://github.com/cometbft/cometbft/blob/v0.40.1/libs/os/os.go#L20-L40) caught SIGTERM and the [node](https://github.com/cometbft/cometbft/blob/v0.40.1/cmd/cometbft/commands/run_node.go#L116-L124) began stopping, in that order. |

A clean exit alone fails the comparison. The second route also rejects a
failed request to terminate the process. The log sequence cannot establish
who sent an external signal, so the test runs with no operator stop.
[ShutdownSample](alignment/ShutdownSample.tla) is shared by rejoin,
cutover, interrupted replacement and retirement. Each input that requires
a stop must produce both TLC histories with identical remaining fields.
The observed tag selects the history after the run. The driver checks
all other fields against that history. The test places no constraint on
which child the OS reaps first.

Only after both processes exit does the test start generation 2. Its first prevote is at the same `H = s+1`, in a
new chain ID with its own signing state and WAL. The previous
generation's app, Comet data and signing files are compared byte for
byte after this vote and again after landing.

**Reading the trace**

Read the raw heights before the normalized rows. Zero denotes an
unavailable head or floor. The key and trust flags describe the
sampled process. Vote 1 is the pending prevote, 2 is inclusion in
a successor-confirmed commit and 0 records neither. The last five
columns give the Inbox generation, nonce, fixed start, ABCI exit code
and launcher stop tag. Zero in either column means no exit sampled.
In modes 5–8 read events 8, optionally 9, and 10 between two samples
of event 1. Those three events describe the peer.

| Event | Observation                                                                                                 |
| ----- | ----------------------------------------------------------------------------------------------------------- |
| 1     | Retain the live prevote and check the stopped stores.                                                       |
| 8     | The generation 1 peer is ready at `s` with its key.                                                         |
| 9     | In modes 7–8 the peer sees a later L1 block after invalidation and stays ready.                             |
| 10    | The Inbox is at generation 2. The old peer's app store still says 1. Both exits have been checked.          |
| 2     | In mode 4 the EL is at `s` and the app has published no start.                                              |
| 3     | Check replay or observer identity before restoring quorum.                                                  |
| 4     | Check vote absence at `H` in modes 3–4 and inclusion at `H+1` in all other modes.                           |
| 5     | Stop the validator at `O`. The other three decide `O+2` and `O+3` without it.                               |
| 6     | Restart its EL and both processes. Check the first observed returning precommit after a peer's sampled tip. |
| 7     | Land through that vote and match the checkpoint's EL and Comet hashes on the ready app.                     |

At event 5 the signing height must lie between the event 4
height and `O+1`, inclusive. The owner record must still name the
validator. Both the file and the owner are checked again before restart.

Events 4–6 report the sampled block, with the peer height in the
Comet column while the validator is offline. Event 7 reports the
two current heads and repeats the vote at event 6. The driver checks
height ordering before collapsing extra blocks. The test compares
each intervening app record with the EL, local Comet block and
peer's Comet block ID during catch-up. It waits for the successor
before reading commit signers because the tip may still have a locally
seen commit.

The two-voter pause creates a pending vote deliberately. During the
later outage one of four equal powers is offline. These runs cover
orderly stops, supersession of a live peer, up to two recoveries and
a fixed fallback set.
They use Anvil finality and a mock landing proof verifier. They give
no timing guarantee or proof of general liveness, WAL durability on
power loss, or ZK proving correctness.

#### Can the launcher restart before CometBFT saves state?

Yes. Take the first block at height 7 after recovery from checkpoint 6.
The app can already report a trusted head of 7 when the block store
holds 7 and CometBFT still has state height 0. A second key check can
also pass. The outcome depends on when the process restarts.

| Launcher poll    | Restart           | First block, v0.40.1 | Later block, v0.40.1           |
| ---------------- | ----------------- | -------------------- | ------------------------------ |
| After app Commit | Before state save | Handshake panics     | Replay the saved response once |
| After app Commit | After state save  | No replay            | No replay                      |
| After state save | After state save  | No replay            | No replay                      |

Run these [two comparisons](alignment/persistence.py) with the Go version
in the [launcher's module](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/go.mod)
and its dependencies cached. The runner builds in a temporary directory
with the Go workspace and module downloads disabled.

```sh
python3 alignment/persistence.py "$TLA2TOOLS_JAR" --traces
python3 alignment/persistence.py "$TLA2TOOLS_JAR" --require-recovery
```

The first command should match the pinned behavior. The second also
requires successful recovery. **It should exit 1 on v0.40.1** after
both comparisons, with `TLC SuccessfulRecovery disk=False promotion=False`.
A failure to build, an unrelated panic or a missing history fails the
comparison itself.

**First read the disk writes.** [PersistenceTrace](alignment/PersistenceTrace.tla)
and [RejoinTrace](alignment/RejoinTrace.tla) share the [disk transitions](BlockPersistence.tla).
The [Go test](alignment/testdata/persistence_test.go) uses the stock
block executor, handshaker and KVStore app with separate LevelDB stores
for the app, blocks and consensus state. One transaction per block changes
the app hash. A new reader sees only the committed app state. The test
checks the block ID, commit, app hash and saved results across opens.

| Event | Observation                                                                            |
| ----- | -------------------------------------------------------------------------------------- |
| 1     | Before saving the target block. Empty stores report zero even at a nonzero checkpoint. |
| 2     | Block and seen commit saved.                                                           |
| 3     | FinalizeBlock response saved. The app has yet to commit.                               |
| 4     | App Commit returned. Consensus state still has its previous height.                    |
| 5     | Consensus state saved.                                                                 |
| 6     | All three stores reopened before the first handshake.                                  |
| 7, 8  | After that handshake and after a second cold restart.                                  |

Each run stops the write sequence at one of events 1–5. At 3 and 4
the test returns an error inside the Commit wrapper. Then it closes
the stores. Read `app block state` as three independent heights and
`response` as presence of the target result. At events 7 and 8,
`result` is 1 for success or 2 for the exact first-block panic above.
`replayed` counts blocks applied by the handshaker. The last three columns
count live FinalizeBlock, Commit and InitChain calls during that handshake.

For a first block above height 1, cuts 2–4 all hit the same panic on
**both** opens. Only cut 4 can release the waiting key before state save.
At height 1 and on later blocks, cuts 2 and 3 need one live Commit.
Cut 4 needs the saved response and zero live commits. A second restart
must replay zero blocks. With no saved block, an empty app can still
receive InitChain at each restart.

**Then read the two key checks.** [PromotionTrace](alignment/PromotionTrace.tla)
uses the transitions of rejoin modes 3 and 4 through the first handshake.
The [Go test](alignment/testdata/promotion_test.go) calls the launcher's
`keyMustWait` with a pending height, no owner marker and synthetic
`/status` replies. It derives the head from the disk reader. Before the
first generation commit, [Info](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L32-L42)
reports zero but [status](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/mod.rs#L344-L358)
reports the checkpoint. Each poll first checks that an untrusted app
still waits, then records the answer for a ready app.

Events 1–5 use the same writes. Event 6 is the ready poll that signals
a restart. It can precede event 5. Event 7 repeats the check on opening
the stores, before the launcher would write the marker. Event 8 reports
the handshake. Gate values 0, 1 and 2 mean no sample, wait and release.
For `initial target poll cut = 7 7 4 4`, both checks release the key,
but the handshake fails at state height zero. Replacing the last 4 with
5 inserts the state save between the polls. The handshake succeeds.
The model counts a signer as running only after that success.
The Go fixture rejects a live FinalizeBlock, Commit or InitChain at
either promotion cut. It also checks the second cold restart even
though the promotion trace ends at the first handshake.

**Check what the launcher opens.** Each promotion run copies the three
closed databases before either handshake. The [launcher test](alignment/testdata/launch_test.go)
starts two fresh processes in sequence on that copy. Each calls
[`newNode`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L135-L159)
with the same temporary FilePV. The fixture sets its last signed height
to the target and supplies a ready `/status` response over a loopback
socket using KVStore's committed height.

On the first open the ownership file is absent at the status query.
By the time CometBFT asks for ABCI Info, the file contains the key's
address. It persists even if the handshake fails. The second process
finds the file already present. For each open the test compares the
database contents and startup result with the direct handshake and
checks that the signing state did not change. A successful constructor
must return a node with the configured FilePV. The test stops before
starting consensus.

The two progress properties assume weak fairness of the finite test
steps, including the scripted peers. They require the unconstrained
schedules to reach a final observation, which can be a blocked start.
`--require-recovery` also runs the stronger `SuccessfulRecovery` properties
on the TLC inputs and checks the Go outcomes in both directions.
The fixture controls the restart point. It does not run the Rust app,
trigger the launcher's own `exec`, measure timing or simulate power loss. The
[live rejoin run](#recovery-with-a-live-launcher-and-three-peers) observed
one such interruption. The [later-block comparison](#crash-between-saving-a-block-and-saving-comet-state)
checks replay against Rust.

**Compare a proposed next-height rule.** Two upstream changes expect the
configured initial height after state height zero. The runner accepts the
reviewed `consensus/replay.go` hunks from [#6174 at 55681312](https://github.com/cometbft/cometbft/pull/6174/commits/55681312a5894818030b9a78c3463493f8376b5b)
and [#6239 at ca65e294](https://github.com/cometbft/cometbft/pull/6239/commits/ca65e294fe6a2cb04ac4cad96c8187781ce06066).
It checks the input and resulting file digests and builds a separate
v0.40.1 copy for each. An updated patch needs fresh review.

```sh
for number in 6174 6239
do
  patch_file=$(mktemp)
  timeout 30s gh api "repos/cometbft/cometbft/pulls/$number/files?per_page=100" \
    --jq '.[] | select(.filename == "consensus/replay.go") | .patch' > "$patch_file" || exit 1
  python3 alignment/persistence.py "$TLA2TOOLS_JAR" \
    --replay-patch "$patch_file" --require-recovery || exit 1
  rm -f "$patch_file"
done
```

Both copies recovered the same 11 previously blocked histories in the
independent runs. The other 31 histories were unchanged. These are
single-file experiments on valid store prefixes. They leave the client
pin unchanged and do not qualify a release, the other changes in
[#22547](https://github.com/taikoxyz/taiko-mono/issues/22547) or a migration.

#### From a running validator to its first vote after recovery

```sh
python3 alignment/cutover.py "$TLA2TOOLS_JAR" --traces
```

[CutoverTrace](alignment/CutoverTrace.tla) keeps one validator in view
throughout the switch. The [fixture](alignment/cutover.rs) leaves it
alone on the old chain with an unsettled suffix beyond the new generation's
first two heights. The two inputs are whether to invalidate the recovery
nonce before `recover` and whether to try the old directories again.
TLC and Rust choose complementary pairs.

1. Sample the old FilePV before restarting it. Check the WAL owner, the
   order of height, round and step, and unchanged bytes at equal positions.
2. The running ABCI and Comet launcher must exit on their own. Verify
   both reasons as above. The ABCI leaves the specific halt in its store. An attempted
   restart withdraws the temporary genesis and refuses on that evidence
   before starting Comet. This differs from discovering a newer generation
   when an otherwise clean store opens.
3. The operator installs fresh stores and separate signing state for the new
   domain. Keep the old data and signer unchanged. With two of four keys
   online, compare the validator's prevote at `c+1` with its saved FilePV.
   Bring up the third. Two peers must have the successor at `c+2` confirming
   all three precommits at `c+1`.

The prevote and precommits can be from different rounds. A test helper
installs the new stores. This run does not measure automatic recovery or
decode the full WAL.

#### What survives an interrupted replacement?

```sh
python3 alignment/interrupted.py "$TLA2TOOLS_JAR" --traces
```

[InterruptedTrace](alignment/InterruptedTrace.tla) extends the cutover
above. Both interruptions occur after the retired validator has exited
and the new home exists. The [operator fixture](alignment/interrupted.rs)
advances L1 while the local processes are away and checks that both
generations' stores and signing files stay unchanged during that pause.

- At event 8, the replacement ABCI has written genesis. Kill only that
  child before starting Comet. Reopen the same app state and require
  the new signing file to remain unused until Comet starts.
- At event 9, the validator has recorded its first prevote at `c+1`.
  Stop both local processes cleanly. At event 10, restart on the same
  home. Check the WAL owner, replayed vote, checkpoint and signing state
  before bringing up the third voter. Confirm the three precommits in
  the successor at `c+2`.

TLC selects each stop separately. Rust also combines both and exercises
the pending-vote stop with a different cancellation and retry history.
Only two of four voters start initially so the pending vote cannot decide
a block. This is a deliberate startup pause. The test does not simulate
two Byzantine validators, storage corruption or an operator crash
before the new home exists.

#### What if the operator waits before creating a new home?

Run [the retirement comparison](alignment/retired.py) with the same
cutover devnet. Leave the original app halted and keep its files.

```sh
python3 alignment/retired.py "$TLA2TOOLS_JAR" --traces
```

At event 3 generation zero has retired. During the gap the
[fixture](alignment/retired.rs) checks the original stores and signing
state across an L1 advance. The checkpoint c stays fixed. Read the
finalized counters at event 11 and the files after installation at event 5.

| `action` during the gap | Generation | Nonce | New signing file |
| ----------------------- | ---------: | ----: | ---------------- |
| 0, wait                 |          1 |     1 | `g1`             |
| 1, invalidate the nonce |          1 |     2 | `g1`             |
| 2, recover again at c   |          2 |     2 | `g2` only        |

Each run tries the retired app after event 11. With `retry = 1` the
operator also tries it before the gap. Each attempt clears the startup
publication and exits on the saved halt at event 4. Check `old_fatal`,
`home`, `g1` and `g2` separately. No attempt creates a replacement.
Only the explicit install uses the current generation. Confirm the
first precommit at c+1 in the successor at c+2.

[RetiredTrace](alignment/RetiredTrace.tla) selects `retry` values 0, 1, 0
for the three actions. Rust selects 1, 0, 1. The temporary deployment
uses the fixture owner. Recovery at a different checkpoint and an
authority change during installation remain outside this comparison.

#### Votes around a checkpoint poll

Run this comparison with the Rust prerequisites above and the Go toolchain
and module cache for the Etna launcher and CometBFT v0.40.1.

```sh
python3 alignment/ballot.py "$TLA2TOOLS_JAR" --traces
```

[BallotTrace](alignment/BallotTrace.tla) follows the same Checkpoint
transitions with one active validator at 42/0. The [Rust fixture](alignment/ballot.rs)
serves the real `ProcessProposal` over a local ABCI socket. A test-only
Echo request samples the app or runs one complete `refresh_trust`.
The [Go test](comet/testdata/ballot_test.go) drives the stock
[prevote](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1382-L1439)
and [precommit](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1479-L1575)
paths. It verifies the queued vote, reloads FilePV and checks the signing
bytes and signature against the vote at each observation. FilePV keeps
only the latest signature. Each poll must read the landing record at the
new L1 block. In mode 5 the app must report that its head is below the
checkpoint, so an unavailable record cannot stand in for that result.

Step 1 samples the trusted prefix. Step 3 delivers X and observes the
prevote. Step 4 feeds that prevote back to form a quorum and observes
the precommit and lock. Step 2 polls before step 3, between 3 and 4,
or after 4. The fixture stops at a fatal poll. The runner compares
9 schedules (33 rows), checks 8 independently scheduled client histories
against TLC and requires rejection of 24 altered histories.

| Mode | New checkpoint    | Result of the poll | Votes observed                                              |
| ---- | ----------------- | ------------------ | ----------------------------------------------------------- |
| 4    | Matches parent 41 | Ready              | Block prevote, block precommit and lock                     |
| 5    | Ahead at 42       | Pending            | Nil prevote and nil precommit, no lock                      |
| 6    | Conflicts at 41   | Fatal              | Neither vote, only a nil prevote or both nil votes, no lock |

Read `mode step head target ready fatal verdict prevote precommit locked disk`.
The durable head stays at 41. The cached target starts at 40. The verdict
is 0 before processing, 1 for acceptance and 5 or 6 for the two rejections.
Each vote is 0 when absent, 1 for X or 2 for nil. The last vote on disk is
0 for none, 1 for prevote or 2 for precommit. In mode 6 compare
`NoHaltBeforeProposal`, `NoHaltBetweenVotes` and `NoHaltAfterNil`.

The fixture supplies a hand-built proposal and a synthetic parent commit
with a local test key. It does not establish that an honest proposer would
produce these inputs. It never delivers the precommit. Polls are serialized
with the two voting steps. Reactor timing, process exit after fatal evidence,
concurrent signing during shutdown and power loss are outside this check.

#### Read a backpressure trace

The [test fixture](alignment/client.rs) sets `U` at genesis. [Step 11](alignment/pressure.rs) submits
X at height 42 with a witness for L1 block 101 and commits on acceptance.
Mode 11 uses `U = 1` and X proves checkpoint 40, so X fails. Mode 12 uses
`U = 2` and the same checkpoint, so X succeeds at the limit. In mode 13,
`U = 2` and X proves 41, leaving one more block on that anchor.

Read each row as `mode step status head anchor cut included finalized proposed peer`.
Steps 12 and 13 include the current tip and finalize that landing respectively.
Their checkpoint heights appear in `included` and `finalized`. Step 14 sends
the latest local build through `ProcessProposal`, `FinalizeBlock` and `Commit`.
The committed `head`, `anchor` and `cut` change only on a commit.

After each step, `status` compares an inherited proposal with a fresh
local build for the next height. The build's checkpoint is `proposed`.
An empty build triggers a retry with the previous rejection label cleared.
Both calls must return an empty placeholder without contacting the EL,
and the retry must report `back_pressure` on its own.

| Status | Inherited proposal                  | Local build                     |
| ------ | ----------------------------------- | ------------------------------- |
| 1      | Accepted                            | Keeps the parent anchor         |
| 2      | Rejected for backpressure           | Empty placeholder, proposed = 0 |
| 3      | Rejected for backpressure           | Uses a new finalized anchor     |
| 4      | No probe at the terminal head of 44 | No build, proposed = 0          |

At steps 12 and 13, `peer` records a separate proposal for the next height
using the included landing. It is 2 for `anchor_not_final`, 1 for acceptance
and 0 when omitted. In mode 13, follow steps `11 12 13 14 12 14`. Once 42
finalizes, the [validator](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L95-L105)
accepts a witness for 42. The [local proposer](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/prepare.rs#L144-L198)
can still build 43 on checkpoint 41. When 43 lands but has yet to finalize,
the proposal for 44 needs checkpoint 42. Compare the [height check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/validate.rs#L287-L309)
with `Within` and `Adopt` in [Checkpoint.tla](Checkpoint.tla).

The projection starts at checkpoint 40 in the three fixtures with a
ready EL. L1 changes occur between local commits. The probes check eligibility
without voting. Each new preparation replaces the previous build. The
model tracks the cut selected for Y and later blocks, while Rust checks
the actual witness and committed hashes. The comparison assumes a fresh
parent anchor outside the periodic refresh heights. It omits trust polls,
retained proposals, pipelined decisions and the deployment-scale limit.

## Reusing a proof after the checkpoint moves

Run `check.py` with `--scenario Settlement --traces`. In
[Settlement](Settlement.tla), `jobs.saved[1]` holds the original packet.
Compare `jobs.sent` to `jobs.saved` after submission. In the original trial
they must be identical, even on rejection.
The proof parent `p` and tip `h` stay fixed. The Inbox reads the current
checkpoint height `c` (`Frontier`) when the transaction executes.

1. Start with `p = 41` and `h = 44`. The proof and blob payload cover
   blocks 42, 43 and 44. The two interior leaves bind the height, EL hash
   and CometBFT hash at 42 and 43.
2. In `NoFirstCut`, a competitor lands 42 first. The Inbox checks the
   first leaf against the record at `c = 42` and settles 43 and 44.
   Read `inbox.records[44].parent`. It is 42 while the proof parent is
   still 41. The node's finalized view can still be at 41.
3. In `NoSecondCut`, competitors advance through 42 to 43. The second
   leaf must match and only 44 settles. Both traces use the full original
   payload. In `NoSecondCutConflict`, only the second leaf's CometBFT hash
   changes. The Inbox rejects it before verification. Dropping the already
   settled prefix fails proof verification
   (`NoSuffixBlobs`).

Compare `NoSkippedCut` with `NoMissingParent`. A landing straight to 43
settles 42 without writing a landing record there. The packet from 41
can still succeed, but a new proof starting at 42 lacks a recorded parent.
In `NoSignalRevert`, a failed SignalService write leaves both the Inbox
and SignalService at 42.

See [SPEC §6.1](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L283-L287),
[EtnaInbox's leaf checks](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L436-L481)
and [checkpoint write](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L588-L607).
Lean's [`land_reuses_proof_at_cut`](https://github.com/taikoxyz/taiko-mono/blob/6d051923d1e3fa0bbc6ff6205de57e6b8fe18fe3/packages/formal/etna/EtnaProofs/Land.lean#L73-L105)
states the assumptions for reusing the same proof, including an unchanged
generation, parent record, L1 reference hash and blobs.
The model checks that the original submission remains possible at every
waiting state. It allows the transaction to wait indefinitely.

### Compare settlement and recovery with Solidity

Run the [alignment check](alignment/check.py) from this directory with
Python 3.10+, Java 17, [Forge 1.4.2](../../protocol/.tool-versions) and
solc 0.8.30. Install the workspace
dependencies with `pnpm install` at the repository root. The
[pinned protocol commit](https://github.com/taikoxyz/taiko-mono/commit/7de6b358ee250178aa9e867efa6304ca6768b9a6)
must be available locally. The runner extracts the contracts and fixtures
from Git into a temporary project and uses the workspace's protocol
`node_modules`. Forge runs offline. Use `--revision <commit>` to compare
another compatible revision. Uncommitted contract edits are excluded.

Check `forge --version` before running the [bond](alignment/bond.py) or
[payout retry](alignment/retry.py) comparisons. These fixtures advance
many blocks in one test transaction. Newer Forge versions can exhaust the
test gas budget. Reproduce a failure with the pinned version before
interpreting it as a difference in behavior.

```sh
python3 alignment/check.py "$TLA2TOOLS_JAR" --traces
```

Both directions use [SettlementTrace](alignment/SettlementTrace.tla)
to observe the shared `Init` and `Next` with two scenarios. The regular
model checks still cover the temporal properties separately.

| Scenario     | TLC histories | Contract calls | Clock advances | Independent Forge histories | Negative controls |
| ------------ | ------------: | -------------: | -------------: | --------------------------: | ----------------: |
| Settlement   |            53 |            122 |              0 |                          12 |                 5 |
| RecoveryRace |            74 |            202 |             44 |                          11 |                10 |

- **TLC to Forge.** The model checks the delivered packet before exporting
  the trial number. [InboxTraceTest](alignment/InboxTrace.t.sol) receives
  only action inputs. The runner compares the initial state and every
  subsequent row. It groups up to 24 complete histories per Forge test
  transaction to stay within the gas limit. The two saved tips in the gap
  trial produce the same request from 42 to 44, counted once.
- **Forge to TLC.** The Solidity test runs its independent schedules in a
  separate invocation without exported inputs. TLC must find a complete
  path for each history, allowing internal steps between calls. The
  runner also submits deliberately inconsistent and truncated histories
  and requires that none match.

For `land`, the first two columns give the actual `LandInput` parent and
tip. For `recover` they give the authorized checkpoint and nonce. Both
are zero for invalidation of nonce 0 and for advancing time. Next come
the trial, status, checkpoint, generation, nonce, five stored parents
at 40 through 44, current generation start, generation of record 42 and
the stored parent at 45.
A missing record has parent 0. Fixture height 0 maps to model height 39.
The first four columns of the initial snapshot are zeroes.

The Settlement scenario uses the following inputs and results.

| Trial   | Input                                                                       | Observed status                           |
| ------- | --------------------------------------------------------------------------- | ----------------------------------------- |
| 0       | Original packet or competitor                                               | 0 success or 1 `AlreadySettled`           |
| 1       | SignalService write fails if reached                                        | 6 `SaveFailed` or 1 `AlreadySettled`      |
| 2       | Parent at skipped height 42                                                 | 2 `MissingParentLanding`                  |
| 3       | First interior leaf omitted                                                 | 3 `LeafCountMismatch`                     |
| 4, 5    | Wrong EL or CometBFT hash at the checkpoint                                 | 4 `FrontierLeafMismatch`                  |
| 6, 7, 8 | Suffix blobs, different proof parent CometBFT hash or changed interior leaf | 5 `ProofRejected` by the fixture verifier |

Read cases 1, 4 and 12 together. Case 1 submits from 41 and records
43 as the parent at 44. In case 4 the checkpoint is 42 when the write
for 44 fails. Both the landing and SignalService record at 44 must
remain absent. In case 12 the competitor has already landed 44, so
the submission to 43 must return `AlreadySettled` before the write.
The harness checks `Landed(p,c,h)` and `CheckpointSaved` on success
and reads back all five landing and SignalService slots after every call.
This includes checking the roots of earlier checkpoints and the absence
of records at skipped heights.

The check covers all nine input variants in the generation-0 Settlement
fixture. It uses real Inbox and SignalService proxies. The harness
injects a revert at the `saveCheckpoint` call for trial 1 and represents
each submitted block with one fixture blob hash. The verifier checks a
statement hash built from the full fixture interval. These are bounded
transition checks. Actual proving, blob contents, other contract errors
and general refinement remain outside their scope. Run the regular
Settlement and RecoveryRace checks separately for temporal properties.

## Does the lander publish the entire job after a competing landing?

[Sections 5.2](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L237-L253)
and [6.3](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L424-L433)
distinguish the batch interval from the heights that still need settlement.
Run this comparison with the Rust dependencies prepared as above.

```sh
python3 alignment/publication.py "$TLA2TOOLS_JAR" --traces
```

Read the first row of case 2. A job starts at checkpoint 100. A competing
landing advances the checkpoint to 105 while the prover is working.
[Runner::step](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L177)
observes that the new checkpoint belongs to the job. The sender still sees
the **original** interval `(100, 110]`, with ten blocks, twenty ordered test
transactions, two blobs and nine interior leaves. A replacement carrying
only 106 through 110 would lose the first five blocks of that job.

| Cases    | What changes                                                            | Expected observation                                                                 |
| -------- | ----------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| 1        | Finalized L1 height is below the last anchor                            | Read the blocks again when the reference catches up                                  |
| 2, 9, 12 | A peer lands at 105, 109 or 101 during proving                          | Submit the unchanged job                                                             |
| 3        | The peer reaches 110 during proving                                     | Rebuild without sending                                                              |
| 4, 5     | Busy prover or reverted transaction, followed by an interior checkpoint | Reuse the original bytes. Only the busy prover needs another proof call              |
| 6, 7     | Prover resource limit                                                   | Halve the next job at the same checkpoint. Discard the cap after a checkpoint change |
| 8, 11    | The peer completes a retained job                                       | Drop it without reading blocks, proving or sending                                   |
| 10       | Cancellation, a new checkpoint and a newer L1 reference                 | Prepare a new job from 105 at the new reference                                      |

[PublicationTrace](alignment/PublicationTrace.tla) tracks the checkpoint,
retained work and the per-checkpoint limit. A row reports the calls within
one poll. The range fields are zero when neither proving nor sending exposed
a batch. Each peer landing or mined receipt (including a revert) advances
the mock L1 by one block. The last three fields identify the L1 head at the
start of the poll, the job's pinned block and the final head. A retained
job keeps its old pin. Blob counts in TLC describe this fixture only.
[The Rust observer](alignment/publication.rs) runs the actual
[batch builder](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/batch.rs)
and encoder. At each proof or send call it decodes the sidecar using
[the client's test helper](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/tests/support/payload.rs),
compares headers and every transaction byte in order, checks the interior
leaves and compares retained batches and proofs. The model and Rust each
supply the same twelve schedules. The input to Rust contains the poll
number, environmental changes and provider replies. The observed batch and
the runner's selected action stay on the output side.

The test chain supplies linked headers with two opaque byte strings per
block. The proof provider, chain data and sender are fixtures. This check
does not execute the transactions, check every decoding rule, generate a
proof or reconstruct a public EL from archived blobs.

### When can two proof tasks release one batch?

Run the [paired task comparison](alignment/proof_pair.py) with the
[Rust prerequisites](#compare-anchor-checkpoint-and-backpressure-decisions-with-the-rust-app).
Use a local Git history containing the [two-task provider change](https://github.com/taikoxyz/taiko-mono/compare/771b9d458cf640d634e31bc85609576b28177b1e...ced0cb0a23b3c6a8549f1ea8c05b3debbb09325c).
The command defaults to `ced0cb0a23b3c6a8549f1ea8c05b3debbb09325c`.
The ordinary publication comparison still defaults to `7de6b358ee`.
To use the [client with optional TLS](https://github.com/taikoxyz/taiko-mono/compare/8d0fdae789e77fce502531553ad29bdccc7959ec...74deb434137206e84d33181416d723d5c7a61aa3),
add `--revision 74deb434137206e84d33181416d723d5c7a61aa3`.
The [fixture adapter](alignment/publication.py) keeps the local HTTP
transport and the per-case proof selection. The client source stays intact.

```sh
python3 alignment/proof_pair.py "$TLA2TOOLS_JAR" --traces
```

The [test](alignment/proof_pair.rs) runs the real batch builder, HTTP
provider and `Runner::step` on a chain fixture with twelve decided blocks.
The local HTTP server holds the first terminal reply until it has seen
the submissions and polls for all required tasks. The inputs select a
case and which task gets the first terminal reply at the server. This
orders the server's replies. The client can read them in a different order.
Both requests in a pair must carry the same job, including its original blobs.
The test decodes the sender's bytes and checks the opaque payloads and
verifier order, SGX (4) then SP1 (6), even if SP1 answered first.

| Case | What the fixture does                                     | What to check                                                            |
| ---- | --------------------------------------------------------- | ------------------------------------------------------------------------ |
| 0    | Both tasks finish                                         | One send covers `(0,12]`                                                 |
| 1    | The rival lands 6, then the second task fails temporarily | Post both tasks again with the original job without reading blocks again |
| 2    | The second task reports a resource limit                  | Rebuild at the same checkpoint with `(0,6]`                              |
| 3    | The transaction reverts, then the rival lands 6           | Keep the pair and resend the full job with no new POST                   |
| 4    | The rival lands 6, then the second task is cancelled      | Discard the old job and prepare `(6,12]`                                 |
| 5    | The rival covers all twelve blocks during proving         | Skip sending even with both results                                      |
| 6    | The first task fails while its sibling is still pending   | Keep the batch without a proof and post both tasks on retry              |
| 7    | The caller selects SGX only                               | One SGX task suffices                                                    |

[ProofPairTrace](alignment/ProofPairTrace.tla) shares
[retention and poll outcomes](alignment/LanderStep.tla) with the
publication comparison. Read case 3 in the printed Rust traces. The
first two events record submission and the first terminal reply. Event 3
shows a failed receipt at checkpoint 0. Event 4 reads checkpoint 6
before the second poll with the proof still held. Event 5 sees a send
and checkpoint 12. After a capacity refusal or cancellation, event 4
instead reports a vacant job as `p = h = 0`. The harness calls the
next step explicitly and checks that the run loop permits the retry.
When a retry needs new requests, the POST replies contain completed tasks.

`posted`, `completed` and `failed` use masks 1 for SGX and 2 for SP1.
Read and send counts start over at the retry. `held` distinguishes no
job (0), the batch alone (1) and a batch with proof bytes (2). The
`provider` column separately identifies no return (0), success (1),
temporary failure (2), capacity (3) or cancellation (4). For cases 2
and 4, `result` is 2 for `Rebuild` in both cases. A check of the poll
result alone would miss a misclassified error.

TLC drives one response order for each dual-task case and the SGX-only
case. Rust chooses the other order for each dual-task case. The service
and sender are fixtures. No real proof, worker scheduling, remote task
persistence, wall-clock deadline or on-chain inclusion is established.
The [live host comparison](#what-happens-when-the-worker-refuses-even-one-block)
keeps its single SGX task when staged against the newer client.

### When can the lander reuse a proof after a reference ages?

Use the Rust, Go, Forge and [local devnet](#repeat-the-checkpoint-sequence-on-a-local-devnet)
prerequisites. Run with the lander's pinned Anvil and Reth images available
locally. Each schedule starts a fresh pair of nodes.

```sh
python3 alignment/reference.py "$TLA2TOOLS_JAR" --traces
```

Start with the [contract rule](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L343-L349).
Age is the L1 block number at the observation minus the number in the
proof request. The [lander](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/l1.rs#L115-L150)
checks the current head. The [Inbox](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L612-L625)
checks the block that executes the transaction. Even immediate inclusion
adds one block.

Lean's [L1 environment](https://github.com/taikoxyz/taiko-mono/blob/7398c48fa6e50221f271132e8e745bcc0f47c6dc/packages/formal/etna/EtnaModel/Land.lean#L47-L55)
supplies a hash or zero. Its [landing rule](https://github.com/taikoxyz/taiko-mono/blob/7398c48fa6e50221f271132e8e745bcc0f47c6dc/packages/formal/etna/EtnaModel/Land.lean#L73-L96)
requires a past reference with a nonzero hash. The TLA+ actions
`Recheck` and `Mine` separate the client's decision to send from the
later lookup. Compare the two ages before checking the stored parent.

| Age at proof return | Extra empty blocks after estimation | Age at execution | Observation                                                                                                   |
| ------------------: | ----------------------------------: | ---------------: | ------------------------------------------------------------------------------------------------------------- |
|                 255 |                                   0 |              256 | The Inbox still uses `BLOCKHASH`.                                                                             |
|                 255 |                                   1 |              257 | The quote used the cheaper path. The Inbox now calls EIP-2935. A paid gas failure can leave the proof usable. |
|                 256 |                                   0 |              257 | The client checks the canonical hash. Estimation and execution already use EIP-2935.                          |
|                 257 |                                   0 |              258 | The client also reads EIP-2935 before sending.                                                                |
|                8189 |                                   1 |             8191 | The extra block still leaves a readable reference.                                                            |
|                8190 |                                   0 |             8191 | This is the last successful inclusion age.                                                                    |
|                8190 |                                   1 |             8192 | The transaction pays for a `ReferenceBlockUnavailable()` revert. The runner rebuilds.                         |
|        8191 or 8192 |                                   0 |          No send | The runner already knows the next block will be too late.                                                     |

For each row, a rival can settle `(0, 2]` during proving. A usable proof
still submits all of `(0, 4]`. A rebuilt proof starts at 2 with a new
reference. Both successful landings record parent 2. A rival that
settles all four blocks leaves no local transaction or second proof.
The [runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L256-L307)
checks the checkpoint before validating the reference.

To review a retry, find the rows starting with `[255,1,2` in the
`native_reference` output. The first receipt failed at age 257. In the
next step, the proof count is zero and a new estimate precedes settlement
at 258. The final poll does no work. Compare `[8190,1,2`, where the second
step requests a new proof. The [test](alignment/reference.rs) checks
the sender, nonce, balance change, signed gas limit, ordered blob hashes,
calldata and stored EL and Comet hashes. The [RPC observer](alignment/reference_rpc.rs)
checks the number and canonical snapshot hash of each client EIP-2935
request. It also checks the Inbox's history calls in the mined transaction.

Each trace row starts with the three inputs `age, delay, rival`. The
remaining fields are `step, p, h, proofs, check_age, history_reads,
attempts, submissions, mined_age, contract_history, receipt, outcome,
checkpoint, parent, canonical_reads`. The fixture samples `check_age`
when it releases the proof or starts a retry. It records zero on the
idle poll. The sample exists even if a rival covered the whole job and
the runner skipped validation.

Two masks distinguish the client's requests. `canonical_reads` tracks
`eth_getBlockByNumber` for the proof's reference number. The observer
starts watching that number after construction, just before the proof
returns. It also watches the previous number until a replacement is
ready and on the idle poll. The client checks the returned hash. The
observer records the request without independently decoding the response.
`history_reads` tracks client calls to EIP-2935. Bit 0 in either mask
records a request before the sender returns a receipt. Bit 1 records a
request afterwards. In the stock runner those phases correspond to the
pre-send check and the recheck after a failed transaction. In `[255,1,2]`
the first step has masks `(3,2)` and the retry has `(1,1)` in that order.
When the rival reaches height 4 first, both masks stay zero.

`contract_history` counts EIP-2935 calls during execution. Receipt codes
0 to 3 mean absent, success, expired reference and propagated gas
exhaustion. Outcome codes 1 to 4 mean waiting, rebuild, settled and
retryable transaction error. An absent transaction has mined age zero.

[ReferenceTrace](alignment/ReferenceTrace.tla) starts at model height
40, maps four decisions to the fixture's heights 1 through 4 and uses
the shared settlement rules. It admits both gas outcomes for the two
inputs where estimation and execution straddle age 256. Only the first
receipt selects between them. The extra `margin_reference` runs increase
the first local quote by one eighth and require first-attempt success.
This controls the experiment. It gives no general gas bound.

With `--traces`, each `ETNA-GAS` line gives the signed gas limit, gas used
and receipt code for one transaction in the following history. Pair the
lines with its nonzero receipts in order. A nested call can exhaust its
gas while the outer transaction uses less than its limit. The
[trace check](alignment/estimate.rs) follows the last child of each
empty revert and requires an out-of-gas frame that used its full nonzero
allowance. In a controlled run `ETNA-QUOTE` gives the original estimate
and the larger first quote.

The [driver](alignment/reference.py) checks the Inbox, SignalService and
mock verifier creation bytecode against a fresh build at the client
revision. The fixture supplies decided blocks and a statement-bound mock
proof. Progress assumes continued steps, successful proof replies, the
fixture's two-block finality lag and no further delay after the first
attempt. This comparison covers neither live voting nor proof generation.

### When can the lander start a small batch?

Run the [comparison](alignment/runner_loop.py) with the
[Rust prerequisites](#compare-anchor-checkpoint-and-backpressure-decisions-with-the-rust-app).

```sh
python3 alignment/runner_loop.py "$TLA2TOOLS_JAR" --collection --traces
```

At second 0 the Inbox checkpoint is 1 and CometBFT reports a tip of 3.
The [test](alignment/collection.rs) configures a minimum of four blocks
and a maximum collection wait of 25 seconds. Each case calls
`Runner::run` once on a paused clock, with a regular poll every 10 or 20
seconds. The table shows when the runner asks for a proof. The test
provider and sender finish within the same clock tick. The last poll
observes the new checkpoint and no further work.

| Mode | What changes while collecting                                         | 10 s polls | 20 s polls |
| ---: | --------------------------------------------------------------------- | ---------: | ---------: |
|    0 | The tip grew to 4. Three blocks are available.                        |       25 s |       25 s |
|    1 | The tip grew to 5. Four blocks are available.                         |       10 s |       20 s |
|    2 | The status request fails once at the original checkpoint.             |       25 s |       40 s |
|    3 | A rival landed height 2, then the status request fails.               |       45 s |       65 s |
|    4 | CometBFT temporarily reports a tip equal to the checkpoint.           |       45 s |       65 s |
|    5 | The generation changed at height 1 and status is unavailable.         |       45 s |       65 s |
|    6 | The checkpoint hash changed for one poll while status is unavailable. |       45 s |       65 s |
|    7 | Two consecutive status requests fail.                                 |       40 s |       70 s |
|    8 | A successful poll separates two failed status requests.               |       35 s |       40 s |

For mode 2 with a 20-second interval, the collection deadline is second 25. The failed poll at second 20 starts a
[retry delay](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L110-L140)
of 20 seconds. The next poll sees an expired wait and starts work at
second 40. A second consecutive failure in mode 7 adds the capped
30-second delay. `max_wait` bounds collection while the sources
respond. It gives no upper bound on retries or settlement latency.

Mode 8 distinguishes the retry delay from the collection timer. With
10-second polls the runner fails at second 10, waits successfully at
20, fails at 25 and lands at 35. With 20-second polls it fails at
20, lands at 40, fails at 60 and observes an idle chain at 80.
Carrying the previous backoff across the success would move the
first landing to 45 or the second run's idle poll to 90. Stopping at
the first sight of the new checkpoint would miss that last retry.

To check a collection timer reset, compare modes 2 and 6. In both runs the
checkpoint at the first and third polls is identical. The client
[reconciles the checkpoint](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L144-L148)
before reading status. The intervening hash in mode 6 clears the
[stored wait](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L309-L319)
even though that status read fails. The next successful poll starts
[a fresh wait](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L193-L208).
The fixture supplies these snapshots and status replies directly.
It does not generate an L1 reorg or roll back any finalized state.

[CollectionTrace](alignment/CollectionTrace.tla) exports all 18 inputs.
Only `mode` and `period` from nine of them enter the Rust test.
Rust chooses the complementary nine. In each row, `now` is the poll
time in seconds. `l1` is the L1 block number and `changed` compares
the checkpoint block hash with the initial hash. `available = 0` tags
a failed status read, with 0 as the placeholder for `tip`. The final
five fields count block reads, proof calls, proved blocks and sender
calls, then give the closing checkpoint height. The progress check
assumes continued polling, the specified recoveries and successful
proof and landing calls.

### When does the lander retry on its own?

Run [the loop comparison](alignment/runner_loop.py) with the
[Rust prerequisites](#compare-anchor-checkpoint-and-backpressure-decisions-with-the-rust-app).

```sh
python3 alignment/runner_loop.py "$TLA2TOOLS_JAR" --traces
```

The [fixture](alignment/runner_loop.rs) calls `Runner::run` once on a
paused Tokio clock. It supplies a chain of 18 decided blocks, a limit
of six per job, a ten-second polling interval and a five-second proof
deadline. The first job lands at 6. The second job encounters three
consecutive failures. A rival can land at 9 or 12 at second 60. In
the remaining cases there is no competing landing.

| Failure on the second job | Poll times through the next attempt (seconds) | What survives each failure |
| ------------------------- | --------------------------------------------- | -------------------------- |
| Temporary provider error  | 10, 20, 40, 70                                | The original batch         |
| Provider stays pending    | 10, 25, 50, 85                                | The original batch         |
| Mined revert              | 10, 20, 40, 70                                | The batch and its proof    |
| Estimate refused          | 10, 20, 40, 70                                | The batch and its proof    |

In the printed Rust traces, look at mode 1, event 5 at second 85. The
prior attempt began at 50. The runner dropped the pending request five
seconds later, then waited 30 seconds. With no rival it proves `(6,12]`.
With a checkpoint of 12 it discards the job without a proof call or send.
Both paths pick up `(12,18]` ten seconds later and reach the first idle
poll at second 105. The [example with checkpoint 9](alignment/test_runner_loop.py)
shows the third deadline case. TLC supplies that input and the Rust run
still proves the entire interval `(6,12]`.

Compare modes 2 and 3 at seconds 10, 20 and 40. Each poll calls the
sender once. A mined revert returns one receipt. A refused estimate
returns none. In mode 3 the fixture passes `AlreadySettled()` through
[the client's error classifier](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L147-L156).
At second 70 the [runner](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/runner.rs#L110-L129)
reuses the proof if the error clears. If the rival reached 12 at second
60, the runner discards the job without calling the sender. In both cases
it processes the next six blocks at second 80 and polls at the tip at
second 90. For actual RPC estimates, pool removal and account nonces,
see [the local network test](#what-if-the-pending-rival-disappears).

The observer counts one poll at each Comet status read. Rechecking L1
after proving or a reverted receipt does not make another status call.
`frontier` and `end` record the checkpoint at the start and end of
that poll. The range is zero if no proof or send exposed a batch.
`pending` measures the lifetime of a pending proof request until its
future is dropped. `sends` counts calls into the sender and `receipts`
counts returned mock receipts. Times use whole seconds on the test clock.

[RunnerLoopTrace](alignment/RunnerLoopTrace.tla) uses the same
[retention rules](alignment/LanderStep.tla) as the publication check.
Only the failure mode and rival height cross into Rust. The timing,
batch, proof calls, reads and receipts come from the running loop.
For the four exported inputs, the progress property assumes continued
polling, a stable decided tip and a backend that recovers after the three
failures. The other seven inputs check observed histories in reverse. The provider and
sender are local fixtures. This run does not measure network latency
or test a worker process restart.

### Which parent does the Inbox actually store?

[The local comparison](alignment/overlap.py) follows the same four races as
publication cases 2, 3, 9 and 12 through
[TxSender](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/src/tx.rs#L102-L155).
Use the [devnet setup](#repeat-the-checkpoint-sequence-on-a-local-devnet)
with the client's `LANDER_ANVIL_IMAGE` and `ALETHIA_RETH_IMAGE` cached.
Run from this directory on a local Docker daemon.

```sh
python3 alignment/overlap.py "$TLA2TOOLS_JAR" --traces
```

Each run uses a fresh local Inbox from the pinned
[lander artifacts](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/tests/bytecode.json).
The [fixture](alignment/overlap.rs) first lands at 100. It pauses the runner
at the proof request, lets another account submit a batch to height `c`,
then releases the proof response. The model projects one poll into three
observations. Look at the `checkpoint` and `parent` columns.

| Rival target | Proof requested | Rival mined      | Runner returned        | Runner sends |
| -----------: | --------------- | ---------------- | ---------------------- | -----------: |
|          101 | 100 links to 0  | 101 links to 100 | 110 links to 101       |            1 |
|          105 | 100 links to 0  | 105 links to 100 | 110 links to 105       |            1 |
|          109 | 100 links to 0  | 109 links to 100 | 110 links to 109       |            1 |
|          110 | 100 links to 0  | 110 links to 100 | 110 still links to 100 |            0 |

The original job still covers `(100, 110]` in every row. The test checks the
sidecar bytes against the supplied blocks, the mined calldata and ordered
blob hashes against the prepared batches, and the stored EL and CometBFT
hashes against the chain fixture. It also reads the receiver's checkpoint
and parent links back from the Inbox. With a rival at 110 the runner
returns `Rebuild` and no second transaction is sent.

Both directions replay the same four targets in separate fixtures.
TLC drives one set of runs with just the rival height. Rust supplies its
own target list for the reverse comparison. The three observations sample
a single fixed interleaving per target. There is no separate model of
transaction propagation. The blocks are synthetic and the verifier checks
the expected statement using a mock proof. The test does not read blobs
from an archive, execute their transactions or follow the result through
a validator's trust poll.

### Can a fresh EL replay the same block twice by mistake?

Run the [overlap comparison](alignment/overlap.py) with the same Docker
setup and the local CometBFT build prerequisites above.

```sh
python3 alignment/overlap.py "$TLA2TOOLS_JAR" --reconstruct --traces
```

[ArchiveTrace](alignment/ArchiveTrace.tla) selects two executions of
[Settlement](Settlement.tla). Subtract 40 from the EL heights.
This shift covers the EL history only. Model record 40 has a predecessor,
whereas the network's genesis record at 0 points to itself. This comparison
leaves the generation start and its CometBFT fields outside the projection.
The initial checkpoint at 41 corresponds to a first landing at 1. The
next lander prepares blocks 2 through 4. Another account lands through
2 or 3 before the original batch lands through 4. Each landing links
to the previous settled height `c`. Its publication still starts at
the proof parent `p` plus one.

The reader waits for `FinalizeLanding` before it imports any block.
The final column records the tip of the finalized Inbox, read at the
same L1 block for the entire run. For a competitor at 3, follow the last
three rows of the trace.

| Publication | Stored parent | Block checked | Cumulative payload calls | EL head | Finalized |
| ----------- | ------------: | ------------: | -----------------------: | ------: | --------: |
| 1 to 4      |             3 |             2 |                        3 |       3 |         4 |
| 1 to 4      |             3 |             3 |                        3 |       3 |         4 |
| 1 to 4      |             3 |             4 |                        4 |       4 |         4 |

[The producer](alignment/collect.rs) uses four validators with CometBFT,
ABCI and Reth. The unsettled limit of three lets the test queue an
ordinary transfer on all four nodes before the first landing permits
block 4. The lander builds both batches from the same checkpoint.
The test checks the [mined inputs](alignment/included.rs), the ordered
transactions and cuts against the decisions, and the three landing records
against a single finalized Anvil block. It stops the producing network.

[A new Reth](alignment/archive.rs) starts at genesis. The test reader
validates each retained sidecar against the mined versioned hashes, decodes
the complete publication and compares earlier heights to canonical headers.
It sends only heights above the actual parent to `new_payload`. It checks
the canonical head after every block, the hash and state root at each
landing, and the recipient's final balance. The trace records the block
height, number of payload calls and head separately.

TLC supplies only the rival height. Rust also runs both heights in a
separately specified order. The comparison covers local genesis replay
in one generation. The verifier checks the expected statement with a
mock proof. Sidecars stay in memory, and the reader is a test helper.
The run leaves public archive retrieval, snapshot import, generation
changes and the complete payload acceptance rules untested.

### Can replay start at an earlier finalized checkpoint?

```sh
python3 alignment/snapshot_archive.py "$TLA2TOOLS_JAR" --traces
```

[SnapshotArchiveTrace](alignment/SnapshotArchiveTrace.tla) starts with the
same two competing landings. At height 4 the original batch still covers
blocks 2–4. Its recorded parent is now the rival endpoint 2 or 3.

The [collector](alignment/collect.rs) checks the Inbox storage proof at
the latest and finalized L1 headers. In mode 33, follow the first four
rows before the new EL starts. The test reader classifies each pair.

| Candidate | Finalized checkpoint | Outcome                                                     |
| --------- | -------------------- | ----------------------------------------------------------- |
| 4         | 3                    | Wait. Only the latest view has the record.                  |
| 4         | 4                    | Ready on retry.                                             |
| 2         | 4                    | Reject. The batch covers 2 but has no landing record there. |
| 3         | 4                    | Ready. Use this earlier endpoint as the seed.               |

A [local writer](alignment/snapshot_el.rs) builds the prefix and stops.
A second Reth opens a copy of its database without the prefix sidecars.
[The reader](alignment/snapshot_archive.rs) checks the seed hash and
state root, walks the headers back to genesis and replays the remaining
publications. In mode 33 the last three `at` values are 2, 3 and 4.
Only 4 needs a payload call. Check the cumulative `calls` against
`head - s` at every row after installation. With a seed at 1, the
reader also replays the rival batch before reading the original.

TLC drives modes 22 and 13. Rust independently chooses 33 and 12.
The run checks the history contract's code, an account and storage proof,
and the recipient's balance at each observed head. It samples state in
one generation. The controller supplies the local database and sidecars.
Public archive retrieval, snapshot distribution and an end-to-end
production importer remain outside the comparison.

### Can a missing or stale blob delay reconstruction?

```sh
python3 alignment/remote_archive.py "$TLA2TOOLS_JAR" --traces
```

Use the same local devnet dependencies as the snapshot run.
[The producer](alignment/collect.rs) mines three one-blob publications
for (0, 1], (1, c] and (1, 4] and stops. The harness moves the sidecars
to a disk archive. A fresh Reth starts at genesis. For each publication,
the [reader](alignment/remote_archive.rs) calls the pinned client's
`BlobDataSource` in blob-server mode using the mined versioned hashes.
[The loopback HTTP server](alignment/remote_archive.py) records the
requested path, response status and served identity.

[RemoteArchiveTrace](alignment/RemoteArchiveTrace.tla) withholds
publication 2 or 3. Its first request returns 404. When `c = 3`, the
first retry returns HTTP 200 with publication 1. The reader must report
a hash mismatch. In both cases the EL head and import count stay fixed
until the correct body arrives. Decode the complete final publication,
including its repeated prefix. Apply only heights above `c` and check
the payment of 123 once at block 4.

For `(c, missing publication)`, TLC drives (2, 2) and (3, 3). Rust
chooses (2, 3) and (3, 2). The fixture schedules retries and coordinates
the [replay](alignment/archive.rs). This covers the HTTP reader and
EL import. Beacon retrieval, public archive availability and autonomous
snapshot distribution remain open.

## When landing races recovery

`RecoveryRace` starts with one authorization already issued for checkpoint
41 and nonce 0. A generation-0 packet ending at 44 becomes available
later. Compare the on-chain outcomes of the recovery attempt (`jobs.auth`)
and the saved submission (`jobs.result`). Other landers can submit their
pending work even if this node has halted or rejected its new genesis.

- `NoLandFirst` advances the checkpoint to 44. Recovery fails its expected
  checkpoint check. Authorization alone leaves landing open.
- `NoRecoverFirst` keeps 41 settled and increments both generation and
  nonce. The old proof from 41 fails even while the node is still on
  generation 0. A proof from 40 also predates the new start (`NoBeforeStart`).
- In `NoNewLanding` the fixture waits for local `Applied = 44` in the
  new generation before submitting a fresh landing through 42. The node
  verifies checkpoint 42. Record 41 still belongs to generation 0 and
  record 42 belongs to generation 1. The proposal label `X` can recur.
  The symbolic EL identity above 41 includes the generation, and the
  CometBFT identity binds that EL block.
- In `NoOldCutAfterRecovery`, the old packet from 41 arrives **after**
  the fresh landing at 42. Its first leaf disagrees with the new record,
  so the Inbox rejects the packet before proof verification. Compare
  `NoRecoverFirst`, where 41 is still the frontier and the old proof
  fails the generation check.

Nonce invalidation and expiry also leave landing open (`NoNonceCancel`,
`NoExpiredAuth`). Compare [SPEC §8.3](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L505-L507)
with [`land` and `recover`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L262-L311)
and the [execution checks](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L516-L521).
Lean's [`recovery_lands_again`](https://github.com/taikoxyz/taiko-mono/blob/6d051923d1e3fa0bbc6ff6205de57e6b8fe18fe3/packages/formal/etna/EtnaProofs/Land.lean#L419-L439)
gives conditions for a first landing at `c + 1`. Neither that existence
result nor a TLC trace guarantees that someone submits the transaction.

### Replay the race against the Inbox

Run the [alignment check](#compare-settlement-and-recovery-with-solidity)
with `--traces` and compare Forge cases 13 through 23. The harness
freezes the two generation-0 statement hashes and the owner calls before
either party acts. It compares the actual calldata with the frozen calls
so an earlier revert cannot hide a refreshed nonce or deadline.
The mock verifier keeps those expectations for the saved submission.
The new landing at 42 uses distinct EL, CometBFT, state root and blob
identities. The harness checks both generation records after every step.

| Trial | Action                                                                                          | Status in this scenario                                                                     |
| ----- | ----------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| 0, 1  | Submit the saved packet ending at 44 from 40 or 41, with a working or unavailable signal writer | 0 success, 6 write failure, 7 `InvalidRange`, 4 `FrontierLeafMismatch` or 5 `ProofRejected` |
| 9     | Owner calls `recover` for checkpoint 41 and nonce 0                                             | 0 success, 8 `CheckpointMismatch`, 9 `RecoveryNonceMismatch` or 10 `AuthorizationExpired`   |
| 10    | Owner invalidates nonce 0                                                                       | 0 success                                                                                   |
| 11    | Advance time from `validUntil` to one second later                                              | 0 clock advanced                                                                            |
| 12    | Land 42 in generation 1                                                                         | 0 success                                                                                   |

- Case 13 lands 44 first. Case 14 recovers first, leaving 41 settled.
  The saved statement from 41 then fails verification. In case 15 its
  parent is 40, below the new generation start, so the range check fails.
- Cases 18 and 19 swap the old submission and the new landing after
  recovery. In case 19 the new record at 42 causes the frontier check
  to fail first. In case 20 a failed signal write leaves 41 intact, so
  recovery and the new landing can still succeed.
- Cases 21 and 22 exercise overlapping failures. The Inbox checks the
  checkpoint before the nonce and the nonce before the deadline.
  The fixture starts exactly at the inclusive deadline.

A complete race requires both the saved submission and the recovery
attempt. Landing 42 after recovery is optional. The model can take
internal steps to restart the node. Forge checks the resulting L1
actions only. The bound covers one owner authorization with rules input
zero. DAO preflight, repeated recoveries and actual node restart stay
outside this comparison.

## Restart and signing history

Run `python3 check.py "$TLA2TOOLS_JAR" --scenario SignerRestart --traces`.
Read `s.phase` for key access and `c.matched` for the last verified
checkpoint. [Restart](Signer.tla) clears the match, even if the target
height stays unchanged (`NoFreshCheck`). An unavailable record
leaves the check pending (`NoRestartMissing`). A confirmed CometBFT hash
mismatch prevents activation (`NoRestartMismatch`).

The [launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L125-L239)
also checks where the key last signed. Suppose the last signature was
at H = 44 and the app has committed 43.

| Signing history and stores                       | Once the app trusts the chain                                                      | Witness                            |
| ------------------------------------------------ | ---------------------------------------------------------------------------------- | ---------------------------------- |
| Known state, original stores and matching owner  | A can resume at 44.                                                                | `NoUnsentReplay`                   |
| Known state, rebuilt stores                      | A must commit 44 locally. A decision by B alone leaves the key offline until then. | `NoRebuiltWait`, `NoRebuiltResume` |
| Known state, rebuilt stores, no quorum without A | The observer can stall at 43 even with a matching checkpoint.                      | `NoRebuiltStall`                   |
| Lost or uncertain signing history                | Even a local commit of 44 cannot restore signing.                                  | `NoUncertainHistory`               |

### Crash after signing and before broadcast

At height 44, round 0, `s.step[s.domain]` records 0 for no vote, 1 for
a prevote and 2 for a precommit. In SignerRestart,
[PersistPrecommit](Finalization.tla) requires a prevote quorum and
advances the file to step 2. A separate transition sends the vote.

1. In `NoUnsentRestart` the file is at 2 and the network has no precommit.
   The restart preserves the file.
2. In `NoUnsentWait` the original stores and restored trust permit the
   key, but there is no matching request. No internal action can finish
   the height. The model allows this wait to last indefinitely.
3. If CometBFT repeats the request, FilePV returns the saved signature
   for the same vote, allowing a timestamp change (`NoUnsentReplay`).
   In `NoReplayCommit`, only A has power. Its repeated precommit reaches
   the network and A commits 44.
4. A nil vote at the same step (`NoRetryConflict`) and a prevote after a
   signed precommit (`NoEarlierStep`) are refused. Neither changes the
   signing file. A matching request can still follow a refusal.

In this comparison the requests are symbolic inputs. The separate
[WAL comparison](#restoring-a-lock-across-rounds) observes the requests
CometBFT actually makes for one recorded suffix. See
[RECOV-8.2](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L498-L501).

### Compare restart decisions with the app and launcher

Run [restart.py](alignment/restart.py) with the Rust prerequisites above,
Go compatible with the pinned `etna-comet/go.mod`, its modules and the
stock CometBFT v0.40.1 consensus test dependencies cached locally.
StoreRestore, Admission, FirstVote, GenerationExit, CheckpointExit, ShutdownRace, ProposalRefresh,
CommitRefresh and CommitReplay need a temporary directory that permits
execution of a local Go test binary and ephemeral TCP ports on loopback.
The runner builds the binary once and runs the Rust socket test with `--ignored`.
Each [ABCI listener](alignment/client.rs) uses its own address. A readiness
probe connects and closes before sending any message. If a child publishes
the fixture, the parent waits for the complete case file before it connects.
Both waits have a five-second limit. The server takes an address, so a port
can become unavailable between reservation and binding. A bind error fails
the test.
The runner uses a single local Git revision for both clients. It accepts
`--revision <commit>` and supports the same `CARGO_TARGET_DIR` as `client.py`.
The launcher must resolve the same unmodified CometBFT module version
and checksum as the stock WAL test.

The [later launcher change](COVERAGE.md#restart-comparison-after-the-signer-change)
at `75399e2f88` adds a logger to `loadSigner` in `start.go`.
The [fixture](alignment/testdata/restart_test.go) calls the selected
revision's loader with that logger when required. It always uses a local
key file here. The same adapter serves generation and Unzen startup.
The launcher still reads the last vote from the chain's signing file.

```sh
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

[RestartTrace](alignment/RestartTrace.tla) projects `Restart`, `ReadRecord`,
`Activate`, `Apply` and `RetryVote` from the shared model. TLC exports only
modes and steps for the clients to replay. The runner checks 40 complete
histories with 148 observations. In reverse, TLC must reproduce 10 histories
selected by the Rust test and reject 13 altered or truncated controls.

The [Rust test](alignment/restart.rs) accepts the candidate for 44, drops
the app, reopens the same on-disk store at 43, aligns the mock EL and queries
`/status`. It checks which L1 block supplied the full landing record.
The [Go test](alignment/testdata/restart_test.go) feeds the response bodies to
`keyMustWait` and uses the fixture chain ID, height and candidate hash
with a temporary FilePV. Physical heights 4 and 5 map to 43 and 44.
The signing file must survive every retry byte for byte. For the same
status at 43 and 44, the initial launch and the post-replay poll must
agree. An app further behind than 43 can cause the launcher to discard
an old owner marker. StoreRestore below covers that case.

Read each row as `mode step head phase target gate disk reply`. The last
digit of `mode` identifies a saved prevote (1) or precommit (2).

| Modes | Restart input                     | Expected admission                |
| ----- | --------------------------------- | --------------------------------- |
| 11–12 | Same owner, same checkpoint 40    | After a fresh match               |
| 21–22 | Same owner, newer checkpoint 42   | After matching 42                 |
| 31–32 | Rebuilt home, no peer quorum      | Wait at 43 despite trust          |
| 41–42 | Rebuilt home, peers can decide 44 | After both trust and local commit |
| 51–52 | Missing signing file              | Launcher refuses to load the key  |

Step 1 reopens the app. Step 2 optionally withholds the slot 257 proof
for one poll, a stuttering step in the model. Step 3 supplies the proof.
Step 4 commits the peer decision. Steps 5, 6 and 7 request a matching
vote with a changed timestamp, a nil vote and an earlier prevote respectively.

- `phase` is acquiring (0), catching up (1) or ready (2). The target is
  zero while the new process has no checkpoint.
- `gate` means waiting for trust (0), eligible (1), waiting for local
  commit (2) or missing signing state (3). `disk` uses the saved vote
  codes above, with zero for an absent file.
- `reply` is zero without a retry, 1 for the original timestamp and
  signature or 2 for a refusal.

Compare the independent histories for modes 41 and 42. In 41 the record
arrives first, so the gate moves from 0 to 2 to 1. In 42 a local commit
while the record is missing leaves it at 0 until the poll succeeds.
A rebuilt home here means an absent or mismatched owner marker.
The app store itself stays intact.
In 51 and 52 the app runs independently of the failed launcher.
The test covers an absent file only. Operators must still withhold a key
whose signing history is uncertain.

This compares handler calls and persisted files. The fixture supplies
the peer decision, the vote requests and a synthetic part set header.
It uses a separate test signer and omits live sockets, process replacement,
committee membership, WAL replay and permission to broadcast. See the
separate WAL check below for lock restoration.

### Does replaying a saved vote still need the signing service?

**A saved prevote can be returned without signing again. A saved
precommit for a non-nil block still needs a new extension signature.**
[FilePV](https://github.com/cometbft/cometbft/blob/v0.40.1/privval/file.go#L302-L361)
signs the extension first, even for empty extension data. It can then
restore the original timestamp and reuse the main signature.
With vote extensions disabled, as in Etna's genesis parameters,
[the consensus caller](https://github.com/cometbft/cometbft/blob/v0.40.1/types/vote.go#L415-L457)
discards the extension signature only after FilePV returns.

Run the [service comparison](alignment/key_retry.py) with Go 1.27.2 or
a compatible toolchain and the launcher modules cached. This runner
defaults to `75399e2f88626cb248be8578d398bf4ff55af07c`, the
[revision with KMS support](COVERAGE.md#restart-comparison-after-the-signer-change).
The other runners keep their existing defaults.

```sh
python3 alignment/key_retry.py "$TLA2TOOLS_JAR" --traces
```

[KeyRetryTrace](alignment/KeyRetryTrace.tla) starts from `SignerRestart`.
It waits until a prevote is durable and a block quorum enables
`PersistPrecommit` at height 44, round 0. A refusal leaves the protocol
state unchanged. On restart it follows the same-home path through
`Restart`, a successful checkpoint read, `Activate` and `RetryVote`.
The [Go fixture](alignment/testdata/key_retry_test.go) supplies the initial
prevote and vote requests. It runs the real launcher loader and FilePV
in two processes against one loopback test server. It reads the signing
file during each refusal and after each successful `SignAndCheckVote`
call. It also checks that the returned vote has no extension signature.

Read `site refusals cut event saved calls reply`. The first three fields
select inputs. Site 0 is the successful control. Sites 1, 2 and 3 refuse
the initial extension, the main vote or the repeated extension respectively.
A positive cut exits on that numbered refusal. Cut 0 restarts after saving
the precommit and before broadcast. The events are 1 for the saved prevote,
2 for a service refusal, 3 for the new precommit, 4 for reopening the file
and 5 for the matching request with a changed timestamp.

For input `2 2 1`, the first process stops at its first failed main vote.
The new process restores the prevote, then repeats the extension request.

| Event | Saved vote | Signing calls so far | Successful vote returned here |
| ----: | ---------- | -------------------: | ----------------------------- |
|     1 | Prevote    |                    0 | No                            |
|     2 | Prevote    |                    2 | No                            |
|     4 | Prevote    |                    2 | No                            |
|     5 | Prevote    |                    2 | Yes                           |
|     2 | Prevote    |                    4 | No                            |
|     3 | Precommit  |                    5 | Yes                           |

`saved` is 1 for a prevote or 2 for a precommit. `calls` counts signing
requests across both processes after setup. It excludes public-key reads.
`reply` is 1 only when the caller receives a vote. Compare `3 1 0`, where
the main signature is already on disk but a refused extension delays
the reply. The file stays at FilePV step 3, represented by `saved = 2`,
throughout that retry.

`RetryProgress` assumes weak fairness of the scheduled steps and a service
that eventually answers successfully. This check covers up to two refusals
and one restart. It measures neither cloud latency nor availability.
Checkpoint matching and the quorum are preconditions for the Go test.
It does not start consensus, send a vote or establish a block deadline.
Add [`--wal`](#restoring-a-lock-across-rounds) to also let consensus
issue the replay requests in a separate test.

### When the app starts below H−1

Run `python3 check.py "$TLA2TOOLS_JAR" --scenario StoreRestore --traces`
for the shared model. The same `alignment/restart.py` command above also
checks [RestoreTrace](alignment/RestoreTrace.tla) in both directions.

FilePV has a prevote at H = 44. Peers have decided 43, while the app
reopens an earlier copy at 42. The [Rust fixture](alignment/handshake.rs)
serves that app over loopback TCP. The [Go test](alignment/testdata/restart_test.go)
calls `keyMustWait` in [launcher order](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L125-L239),
first at launch and then at each poll after the [ABCI handshake](https://github.com/cometbft/cometbft/blob/v0.40.1/node/node.go#L377-L389).
Each call reads the live app's `/status`. A test-only Echo schedules one
real trust refresh against mock L1 in place of periodic polling.

The [stock handshaker](alignment/testdata/stock_handshake_test.go) reads `Info`
at 42 and replays zero or one block from an in-memory Comet store.
The test checks the replay count, then reads `Info` again. Each response
must report the expected height and EL hash. On commit the Rust test
checks the persisted Comet hash against the `FinalizeBlock` request.
At 43 it also compares every other state field with the original commit.
The original Rust fixture used a symbolic Comet ID. Go computes the
block IDs and part sets for 43 and 44 from the accepted envelopes and
fixture headers, and uses the ID of 44 for the saved prevote.

| Mode | Comet home                   | Observation                                                                                        |
| ---- | ---------------------------- | -------------------------------------------------------------------------------------------------- |
| 61   | Original, including block 43 | The initial check at 42 leaves the owner intact. After replaying 43, trust permits resuming at 44. |
| 71   | Restored, no owner marker    | The key waits for both a local commit of 44 and trust, in either order.                            |
| 81   | Stale owner, cleanup control | The observer clears the marker at 42 before block sync, even if trust is pending.                  |

The [restore procedure](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/README.md#L541-L547)
requires operators to remove the copied `data/cs.wal` before the first
start. A copy already at H−1 can still name the key without retaining
its lock. Below H−1, a waiting launcher calls `forgetOlderStores` when
the handshake returns, before starting block sync. An original home
that replays 43 in the handshake keeps its marker. A rebuilt home at
42 loses it. Polling for trust does not change the file.

Mode 81 exercises that ordering in a separate launcher child with a
matching marker and an untrusted app. It also schedules the trust refresh
before catch-up, after 43 or after 44 in the stepwise replay. Compare
`NoUntrustedCleanup` and `NoLateRestoreTrust`. A separate Go control
requires a malformed status reply to fail cleanup and preserve the file.

Read the 14 histories (80 observations) as
`mode step head phase target gate disk owner handshake`.
Step 8 applies 43, 9 queries at launch and 10 starts post-handshake
polling. After 10 each app update includes a poll. Gate 4 means the
launcher did not query that status. Owner 1 means the file still contains
the address. The test checks the file before a successful relaunch would
write it. The final column starts at zero and records the height from
`Info` immediately after handshake. In mode 61 it becomes 43 at step 8.
In modes 71 and 81 it becomes 42 at step 10 and stays 42 through later
peer commits. Eight independent histories go back to TLC with 16 negative
controls, including a missing handshake and an incorrect replay height.

Skipping a handshake with no blocks to replay leaves the first eight
columns unchanged. One negative control sets the last column to zero
throughout a mode 71 history. TLC must reject it.

The test drives one socket sequentially with a mock EL and L1. The
prefix at 42 has a synthetic store descriptor. A single test validator
signs the peer commits, independently of the FilePV used to test
admission. In these three modes the Comet block and state stores have
the same height at handshake. Later peer decisions use stock
`ExecCommitBlock` with supplied blocks. This checks eligibility to use
the key. The separate WAL test below covers the lock at an undecided height.

### Crash between saving a block and saving Comet state

The same `alignment/restart.py` command runs [CrashTrace](alignment/CrashTrace.tla)
over StoreRestore's shared `Init` and `Next`. The observer has a prevote
at 44 and no owner marker. Peers have decided 44. The projection starts
observing when the app has aligned with its EL and has yet to refresh
trust. It counts each shared `Apply` as one successful `FinalizeBlock`
and `Commit` pair. The Comet store heights and crash points are inputs
to this comparison. TLC does not model the database implementation.

The fixture uses stock `BlockExecutor.ApplyBlock` for 43 and 44, including
validation of the preceding commit. At 44 it interrupts the ABCI call
[after Comet saves the result and before it saves state](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L321-L371).
The block store must contain 44 and Comet state must still be at 43.
The Rust test creates a fresh app from its durable store and runs startup
alignment again. It retains the original execution result only to check
the recovered state.

| Mode | Interruption                             | Initial app head | Blocks counted by Comet | Live Rust commits during recovery |
| ---- | ---------------------------------------- | ---------------- | ----------------------- | --------------------------------- |
| 91   | Before sending Commit                    | 43               | 1                       | 44                                |
| 101  | After Commit returns                     | 44               | 1                       | None                              |
| 111  | Before sending Commit, EL restored at 42 | 42               | 2                       | 43 and 44                         |

In mode 101 the [handshaker](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L407-L459)
uses the saved response to advance Comet state. Calling the live app
again would repeat a durable commit. In mode 111 the app still has a
file for 43, but reports the latest retained height the EL holds.
Every path must converge at 44 with the expected Comet ID, EL hash,
application state and saved response. A second handshake must replay
zero blocks and preserve that state.

The 12 histories (59 observations) extend the previous row with
`comet finalized commits`. These are the reloaded Comet state height
and the Rust handler's two call counts since restart. Step 11 runs
recovery. If trust is fresh before step 9 in mode 101, the app at 44
already permits the key. Step 11 still runs, without a waiting poll.
The fixture observes the gate only and leaves the owner marker absent.
Six independent histories return to TLC with 12 negative controls.

The interruption is an injected call error. The test keeps the socket
and in-memory Comet databases open. It omits full node startup, writing
the marker on admission, P2P block sync, process replacement, storage
failures and timer races. The trust refresh can occur before or after
the handshake, outside its internal ABCI calls.

### From an observer to a node with FilePV

[OwnerTrace](alignment/OwnerTrace.tla) projects the same StoreRestore
model through the [launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L82-L177).
A successful poll requests a restart. The new process checks the app
again and writes `data/cs.wal/validator-key` before constructing the
node. The model uses `ENABLED Activate` for eligibility and takes
`Activate` only on successful startup with FilePV.

| Mode     | Head | Initial marker             | Expected result once the app trusts the chain                                  |
| -------- | ---- | -------------------------- | ------------------------------------------------------------------------------ |
| 121      | 43   | Same key                   | Resume with the saved prevote at 44                                            |
| 131, 141 | 43   | Missing or another address | Start as an observer even after another launch                                 |
| 151, 161 | 44   | Missing or another address | Write the current address and start with FilePV                                |
| 171      | 44   | Directory at the file path | Fail before handshake, then succeed after the test removes the empty directory |

The [driver](alignment/testdata/owner_test.go) applies 43 and optionally 44 with
the Rust app and on-disk Comet stores. The [child](alignment/testdata/owner_process_test.go)
runs the pinned `newNode` and stock `Node.Start`. An observer must report
a negative poll with the expected reason before the driver can refresh
trust or kill the observer. Two further log messages let the driver
interrupt startup before `unix.Exec` or
after the atomic write. A completed start reports the concrete
`Node.PrivValidator()` type. The installed FilePV must match both the
configured public key and the saved signing state. Each observation
checks that the signing file remains byte-for-byte intact.

Read the 19 histories (117 observations) as
`mode step head phase target disk owner event query info`.
The first five columns and the saved vote use the conventions above.
Owner 0 is absent, 1 matches, 2 is another address and 3 is a directory.
Step 1 samples the prepared prefix and step 3 refreshes trust.

| Step   | Operation                                                          | Observed event                                                                               |
| ------ | ------------------------------------------------------------------ | -------------------------------------------------------------------------------------------- |
| 9, 18  | Start a child or let the launcher exec itself                      | Waiting for trust (1), marker written (3), rename failed (5) or waiting for local commit (6) |
| 12     | Let the observer act on a successful poll                          | Ready to exec (2)                                                                            |
| 14     | Continue past the marker write                                     | Node started with FilePV (4)                                                                 |
| 15, 17 | Kill and reap the child, also remove the test directory at step 17 | No launch event (0)                                                                          |

During steps 9, 12, 18 and 14 the Rust handler counts `/status` and
`Info` requests. An observer makes three status queries at startup,
one at entry, one for cleanup after the handshake and one on the first
poll. Step 12 requires a fresh
poll after the trust refresh. These columns are zero outside
the measured windows. In mode 151, compare steps 12, 18 and 14. The
marker is absent at 12. Step 18 queries the app again and leaves a
matching marker before any handshake. Step 14 completes the handshake
and confirms the identity. Eight independent histories go back to TLC,
which must reject 19 altered or truncated histories.

The app stays up throughout each history. Only the Go process restarts.
The fixture uses a separate test key outside the voting set, no external
peers, mock L1 and EL, and a fixed prefix. It checks key installation.
It does not establish WAL completeness, a subsequent vote, durability
across power loss, or the timing of concurrent startup and shutdown.

### When does a restarting validator get its key?

Run the first command for the shared model and the second for client replay.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario Admission --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

[Admission](Admission.cfg) uses the rebuilt home from StoreRestore. The
app starts at 42 with a saved prevote for 44. The client traces begin
after the app has committed 44, with no owner marker. Only Go restarts.
[Signer](Signer.tla) splits activation into three actions for this fixture.

1. `RequestExec` moves `s.launch` from `observer` to `requested`. The
   observer sees a positive poll and signals `keyReady` (step 12).
2. `CheckOnExec` runs the replacement process's eligibility check
   (step 18). The [launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L82-L177)
   queries the app's current `/status`. A negative result returns it
   to `observer`. On success it writes `validator-key` (`written`).
   This action combines the positive check and successful write.
3. `StartWithKey` completes startup (`installed`, step 14). The driver
   inspects the node's actual FilePV and saved vote after `Node.Start`.
   No further launcher trust query occurs in this interval.

The [app's trust worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L120-L231)
reads finalized L1 independently of `/status`. [AdmissionTrace](alignment/AdmissionTrace.tla)
selects eight histories from the shared transitions. Each starts with
`1 9 3 12`, reaching a positive poll for checkpoint 40. Read the
remaining steps with the same columns as OwnerTrace above.

| Mode     | Steps after the first positive poll | What the driver observes                                                                                                                                         |
| -------- | ----------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 181      | `19 18 20 12 18 14`                 | The app learns of checkpoint 42 but cannot read slot 257. The new process stays an observer. A retry at the same L1 block matches 42 and a second exec succeeds. |
| 191      | `21 18 14`                          | A single refresh observes and matches 42 before exec.                                                                                                            |
| 201      | `18 19 14`                          | After the marker write the app learns of 42 with slot 257 unavailable. The node starts with FilePV while the app reports the comparison pending.                 |
| 211, 221 | `22` or `18 22`                     | The app observes generation 1 at checkpoint 40 and halts. The marker remains absent before exec or present after the write.                                      |
| 231      | `19 20 18 14`                       | The retry succeeds before the first exec.                                                                                                                        |
| 241      | `23 18 14 25 20`                    | L1 advances to 42. The launcher sees the cached match at 40. A refresh after startup observes the pending target and a retry matches it.                         |
| 251      | `24 18 14 26`                       | L1 changes generation. The launcher sees the cached match. The first refresh after startup halts the app.                                                        |

In mode 201 compare the last two rows. The target stays at 42 and phase
stays at 1 (pending) as event 4 confirms FilePV. `NoPendingInstall`
requires installation to be enabled **while the comparison is pending**.
Mode 241 reaches the pending state only after installation.
[SYNC-9-6a and SYNC-9-10](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522-L524)
describe keeping an already running key and checking trust on startup.
Which instant counts as admission between the last check and node startup
remains a specification question.

The [test handler](alignment/handshake.rs) schedules refreshes with ABCI
Echo requests against mock L1 and EL. The generation fixtures change
`recoveryGeneration` at the same checkpoint. They stop at detection
of the higher generation and omit the new generation's bootstrap.
In `NoHaltAfterWrite` the owner marker survives the stop. The test uses
a halt hook to check the reason and verifies durable fatal evidence and
worker exit. The Go driver checks EOF and the launcher's exit.
The final row of a halt trace uses phase 3 and event 7,
retaining the last observed head and target because the app can no longer
answer. The comparison covers 60 observations in eight histories and
rejects 22 altered or truncated histories. These controlled schedules
establish neither voting behavior nor a bound on shutdown time.

### First prevote after key installation

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario FirstVote --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

Admission uses a key outside the fixture's voting set. [FirstVote](FirstVote.cfg)
uses the sole validator's key and begins with a rebuilt home at 44. Its
saved precommit matches the block store's seen commit, including the sign
bytes. The comparison covers membership at 44 and 45 only. The model uses
B for the earlier decision at 43 and the client uses the same disposable
validator throughout. Client heights 1, 3, 5 and 6 map to 40, 42, 44 and 45.

Start with **282**. The launcher checks trust and writes the owner marker
at step 18. The app then observes checkpoint 42 while slot 257 is
unavailable (19). It reports `catching_up` both when the node starts
with FilePV (14) and after CometBFT prevotes the block (27).
[SYNC-9-6a and SYNC-9-10](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522-L524)
allow a running validator to keep the key during a pending comparison.
Mode 292 exercises that case. Mode 282 leaves open whether the successful
check or the subsequent node startup defines admission.

The FirstVote trace groups [proposal signing, validation and the first
prevote](Finalization.tla) into one observation at step 27. The model
keeps the three transitions separate. The proposer can read the latest
finalized L1 state (`c.included`) while the trust worker's last observation
(`c.final`) may lag. With `U = 4`, checkpoint 40 serves through 44.
[Preparation](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/prepare.rs#L142-L174)
can move to an anchor proving checkpoint 42 for block 45.
[ProcessProposal](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L79-L121)
checks the anchor's [EL ancestry](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/checkpoint.rs#L14-L40).
The worker still needs slot 257 to complete the trust check.

| Mode | Steps after `1 9 3 12` | First outcome                                                                          |
| ---- | ---------------------- | -------------------------------------------------------------------------------------- |
| 262  | `21 18 14 27`          | Block after matching 42 before exec.                                                   |
| 272  | `19 18 20 12 18 14 27` | The first exec stays an observer. A retry and second exec lead to a block vote.        |
| 282  | `18 19 14 27`          | Block with the comparison pending before startup.                                      |
| 292  | `23 18 14 25 27`       | Block with the comparison pending after startup.                                       |
| 302  | `18 19 14 20 27`       | Block after a successful retry before voting.                                          |
| 312  | `18 14 27`             | Nil. The anchor still shows 40 (`back_pressure`).                                      |
| 322  | `24 18 14 26`          | The worker detects generation 1 first. The app halts and the signing file stays at 44. |
| 332  | `23 18 14 27`          | Block using 42 while the worker still reports a match at 40.                           |
| 342  | `24 18 14 27`          | Nil. Preparation sees generation 1 first (`superseded`).                               |

Both nil paths produce an empty placeholder that the app rejects.
Generation 1 also has checkpoint 40. The model checks `s.prepare45`
separately so the height limit cannot hide a missed generation check.
The final row uses event 8 for a block, 9 for nil due to backpressure,
10 for nil due to supersession and 7 for a halt. The disk column moves
from 2 to 3 for either kind of prevote. These are trace codes.
`s.step` retains the history at 44 and `s.vote45` records the new vote.

**When must the node halt?** [RECOV-8-16](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L476)
requires a safety halt when the node's own finalized L1 view shows a
different generation. In 342 the [local proposer](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/prepare.rs#L254-L295)
reads that view before the worker runs. The [client test](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/tests/prepare.rs#L384-L394)
expects a preparation refusal. The trace shows a signed nil vote follows.
Does the halt obligation apply at this first local read or when the trust
worker observes the change? The model records the client's behavior and
leaves that question open. In 322 the worker acts first and no vote follows.

The [Go child](alignment/testdata/owner_process_test.go) pauses stock CometBFT
v0.40.1 before proposal construction and immediately after it
[signs and queues the vote](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2513-L2548).
It verifies the signed proposal, [prevote](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1382-L1439)
and FilePV bytes. The [parent](alignment/testdata/owner_test.go) checks the
proposal hash, verdict and preparation reason against the [Rust app](alignment/handshake.rs).
The comparison covers 76 observations in nine histories and rejects 22
altered histories. Mock L1 and EL responses and scheduled worker polls
control the inputs. The test ends before delivery to peers, precommit
or a decision at 45. It measures no network timing or quorum behavior.

### Generation change through process exit

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario GenerationExit --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

[GenerationExit](GenerationExit.cfg) continues the FirstVote fixture at
checkpoint 40. Follow mode **372** from step 24. L1 finalizes generation 1
while the observer still has a match at 40. The launcher installs the key
using the cached result. Preparation sees the new generation, produces
a placeholder and the app rejects it. The sole validator's nil prevote
supplies the [nil quorum](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1524-L1540)
for a nil precommit. The app head stays at 44.

| Mode | Steps after `1 9 3 12` | Last signature observed | Result                                                           |
| ---- | ---------------------- | ----------------------- | ---------------------------------------------------------------- |
| 352  | `24 18 14 29 30`       | Precommit at 44         | Worker acts before proposal construction.                        |
| 362  | `24 18 14 27 29 30`    | Nil prevote at 45       | Worker acts before CometBFT processes its vote.                  |
| 372  | `24 18 14 27 28 29 30` | Nil precommit at 45     | Worker acts during precommit wait.                               |
| 382  | `18 14 27 28`          | Nil precommit at 45     | Backpressure alone. Generation stays at 0 and the store reopens. |

Step 28 (event 11, disk 4) checks the signed precommit and its FilePV
bytes, then releases consensus into [precommit wait](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2390-L2406).
For the first three modes the [Rust harness](alignment/handshake.rs)
runs ABCI in a separate process with the production exit hook.

1. Step 29 (event 12) enables the next [worker tick](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L259-L279).
   [Trust refresh](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L143)
   records the generation mismatch. The test requires ABCI EOF and checks
   the server process exits with code 2.
2. Step 30 (event 7) confirms the [Go launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L84-L91)
   detected a disconnect and exited. These steps order the driver's
   observations. The OS may schedule either socket observer first.
   The driver reads the signing file and owner marker again at both
   steps and carries forward the last head and target without querying
   the stopped app.
3. After both processes exit, the parent reads the durable fatal evidence
   and calls [`App::open`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L176-L202).
   The [persisted reason](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/mod.rs#L301-L306)
   blocks startup before publication. This assertion sits outside the generation trace.

In the model, [Discover](Recovery.tla) marks the app halted and
[ExitLauncher](Signer.tla) records the subsequent exit. This configuration
assumes the worker can run and L1 responds after key installation. Under
weak fairness a generation change then leads to exit. GenerationExit excludes
new signatures after the halt. The client checks 38 observations in four
controlled histories and rejects 17 altered histories. It holds consensus
before the proposal in 352 and after the prevote in 362. Mode 372 allows
consensus to run with a test precommit timeout of 15 seconds. These
schedules leave the RECOV-8-16 timing question above open. They provide
no bound on shutdown latency and do not cover arbitrary in-flight signing,
a second round or an operator repair.

### Checkpoint mismatch through exit and restart

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario CheckpointExit --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

[CheckpointExit](CheckpointExit.cfg) keeps generation 0. The app has
committed through 44 and matched 40. At step 23, L1 supplies a new
checkpoint at 42. Its EL hash matches the committed chain, so the
proposal at 45 can pass the anchor check. Only the CometBFT hash differs.
[Settlement](Settlement.tla) puts that difference in the symbolic packet
and the Inbox record. It checks that the slot 257 reply preserves both
stored hashes. The fixture supplies the conflicting external history
as input. It does not show how a conflicting certificate could arise.
The launcher installs FilePV using the cached match before the next
[trust comparison](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L149-L188).

| Mode | Steps between installation and worker poll | Last signature on disk                 |
| ---- | ------------------------------------------ | -------------------------------------- |
| 692  | None                                       | Precommit at 44                        |
| 702  | `31`                                       | Proposal at 45                         |
| 712  | `31 32`                                    | Proposal at 45, now accepted           |
| 722  | `31 32 27`                                 | Block prevote at 45                    |
| 732  | `31 32 27 34`                              | Block precommit at 45, before decision |

Read the common suffix `29 30 43` in [AdmissionTrace](alignment/AdmissionTrace.tla).
At 29 the [Rust worker fixture](alignment/handshake.rs) checks the slot 257
read at L1 block 68, the matching EL hash and the conflicting CometBFT
hash at fixture height 3 (model height 42). It requires fatal evidence
and process exit code 2. The [Go driver](alignment/testdata/owner_test.go) checks
EOF, then confirms launcher exit at 30. Both steps reread the signing
file and owner marker. The last observable status still names 40.

At 43 (event 31) the parent calls `App::open` on the same files. It
checks the persisted halt reason, unchanged app state and absence of a
published start. No launcher runs here. The row carries forward the last
target, signing file and owner observations. The five schedules cover
60 observations per direction and reject 18 altered histories.

The model supplies one landing and a responsive worker. Under weak
fairness, a requested exec leads to a blocked reopen. In
`NoReopenAfterReadMiss` the first record read is unavailable.
A later read confirms the CometBFT mismatch, halting the worker
and blocking a reopen.
This extra path runs in TLC only. The process tests pause consensus
at each boundary and assume the evidence write succeeds. They do not
cover a simultaneous signing call during shutdown, power loss or repair.

### Votes between ABCI disconnect and launcher exit

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario ShutdownRace --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

The app halting and Go exiting are two observable events. In
[ShutdownRace](ShutdownRace.cfg) the app has already accepted the proposal
at 45 before detecting the checkpoint mismatch above. It revokes trust, saves fatal
evidence and closes the socket. The running Go process still owns FilePV.
Stock CometBFT can [prevote using that verdict](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1410-L1439).
In this fixture A alone has quorum at 45 and vote extensions are off, so
[signing the precommit](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2417-L2511)
also needs no further ABCI reply.

**Specification boundary.** [SYNC-9-6a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522)
sets the cutoff at CometBFT process exit. Until then it permits a
prevote or precommit on a proposal the app accepted before the halt.
Modes 742, 752 and 762 exercise that interval after the app has saved
the halt reason. No vote appears after step 30.

The [process test](alignment/testdata/owner_process_test.go) pauses the
[proxy](https://github.com/cometbft/cometbft/blob/v0.40.1/proxy/multi_app_conn.go#L129-L156)
and [launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L82-L90)
at their disconnect log calls before either can end the process.
The parent sees both pauses at 29. It releases the consensus loop one
vote at a time, checks the actual signed block and FilePV state, then
releases both exit paths at 30. No status query follows EOF.

| Mode                 | Last event before the halt | Steps from disconnect through refused reopen | Last signature at exit |
| -------------------- | -------------------------- | -------------------------------------------- | ---------------------- |
| 712 (CheckpointExit) | Accept                     | `29 30 43`                                   | Proposal               |
| 742                  | Accept                     | `29 44 30 43`                                | Prevote                |
| 752                  | Prevote                    | `29 45 30 43`                                | Precommit              |
| 762                  | Accept                     | `29 44 45 30 43`                             | Precommit              |

[Signer](Signer.tla) records the last ballot at the halt. TLC reaches
all four outcomes. [CheckpointOrder](Checkpoint.tla) permits only the
ordered votes on this accepted proposal while Go is still installed.
The three new schedules compare 41 observations in each direction and
reject 15 altered histories. The test holds consensus before it consumes
the final vote. It establishes a possible signing order. It measures
neither its frequency nor message delivery, block decision or settlement.
The mismatched checkpoint is supplied as input as in CheckpointExit.

### Trust refresh between proposal and prevote

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario ProposalRefresh --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

Start with **432**. The validator signs a proposal at 45 using a generation
0 anchor from L1 block 68 with checkpoint 42. The fixture then finalizes
recovery at L1 block 69. The checkpoint stays at 42 and the original anchor
remains canonical. [ProcessProposal](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L83-L122)
checks that anchor and accepts the proposal. With the periodic trust check
still held, CometBFT signs a **block prevote**. The next released check
reads generation 1 and the app halts. This differs from 462, where
preparation already sees generation 1, returns a placeholder and the
validator prevotes nil.

The [shared transitions](Finalization.tla) separate `SignProposal45`,
`Process45` and `FirstPrevote`. The [Go fixture](alignment/testdata/owner_process_test.go)
pauses stock consensus after the [proposal signature](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1273-L1289)
(step 31) and after the [application verdict](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1418-L1439)
(32). The driver checks the FilePV bytes and matches the proposal hash
to the Rust verdict when present. Disk code 5 denotes the signed proposal,
3 the prevote. Step 33 advances the mock L1 view without refreshing trust.
Steps 29 and 30 retain the exit and restart checks above.

Each trust read in the admission scenarios uses the current finalized
view. After recovery, [observe_latest](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L148-L219)
detects the new generation before updating the target or comparing the
record. [CheckpointOrder](Checkpoint.tla) requires both the target and
the last match to stay unchanged in the old process. These schedules
exclude a trust read already in flight when recovery finalizes.

| Mode | After `1 9 3 12`             | Observed before exit or end of control          |
| ---- | ---------------------------- | ----------------------------------------------- |
| 392  | `24 18 14 31 29 30`          | Signed placeholder, no verdict                  |
| 402  | `24 18 14 31 32 29 30`       | Rejected placeholder, no vote                   |
| 412  | `23 18 14 31 33 29 30`       | Signed envelope, no verdict                     |
| 422  | `23 18 14 31 33 32 29 30`    | Accepted after recovery, no vote                |
| 432  | `23 18 14 31 33 32 27 29 30` | Accepted after recovery, block prevote          |
| 442  | `23 18 14 31 32 33 27 29 30` | Accepted before recovery, block prevote         |
| 452  | `23 18 14 31 32 27`          | Stable generation, block prevote, store reopens |
| 462  | `24 18 14 31 32 27 29 30`    | Rejected placeholder, nil prevote               |

**A due tick can wait.** Two additional [Rust checks](alignment/worker.rs)
run the real [AppService worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L253-L290)
with a paused Tokio clock. Start with trust matched at L1 block 68.
While a mock EL call delays either proposal method for 1.5 seconds,
finalize recovery at 69. At 1.1 seconds queue a status query. The worker
finishes the proposal method, answers the queued query with cached
`Ready` at 68, then takes the overdue tick and persists the halt reason.
The test observes handler order. It uses a recording halt hook and
does not drive a signer.

The eight process schedules compare 92 observations and reject 18 altered
histories. They stop by the first prevote at 45. The model combines
preparation and proposal signing and assumes a responsive trust worker.
The two queue checks are client assertions outside TLC. These results
give no bound on poll latency or evidence of a block commit, a signature
after the worker's halt, or settlement on the previous generation.

### From a block prevote to local commit and settlement

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario CommitRefresh --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
python3 alignment/check.py "$TLA2TOOLS_JAR" --traces
```

Start with **502**. As in 432, A signs the envelope at 45, the fixture
finalizes recovery at 42, and A prevotes the block. A has all the power at 45. Its own block precommit can decide the block before the next trust poll.
Compare the four places where the driver releases that poll. Each row
extends the previous prefix by one step, then ends with steps 29 and 30.

| Mode | Last step before poll | Event | Observation                                                                               | Durable app height |
| ---- | --------------------- | ----- | ----------------------------------------------------------------------------------------- | ------------------ |
| 472  | 34                    | 17    | FilePV has the signed block precommit (disk 6). Consensus has yet to consume it.          | 44                 |
| 482  | 35                    | 18    | CometBFT has decided 45. Its block store still ends at 44.                                | 44                 |
| 492  | 36                    | 19    | CometBFT has saved 45 and its commit. The EL has adopted 45 and ABCI has a pending state. | 44                 |
| 502  | 37                    | 20    | ABCI has committed 45. CometBFT has yet to save its updated consensus state.              | 45                 |

The [Go fixture](alignment/testdata/owner_process_test.go) checks the signed proposal,
votes, stored block ID and seen commit around the [decision](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1736-L1782),
[FinalizeBlock response](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L290-L326)
and [Commit response](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L473-L490).
CometBFT saves [its state later](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L356-L369).
The [Rust fixture](alignment/handshake.rs) checks the accepted Comet hash,
execution hash, anchor, pending state and app files. The canonical EL head
must be 44 at steps 34 and 35 and 45 at steps 36 and 37.
[FinalizeBlock](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L43-L108)
receives a cached verdict. [Commit](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L342-L360)
advances the durable height. The model remembers that FinalizeBlock returned
in `f.finalized45`. It does not restore pending state after exit.

Modes 542, 552, 562, 512 and 522 move recovery to after steps 27, 34,
35, 36 and 37 respectively. All release the worker after Commit. In all
nine recovery runs the worker sees generation 1, the app exits with
persisted fatal evidence and the same store refuses startup. In 532
generation 0 stays current and the app reopens at 45. The ten histories
compare 161 observations and reject 15 altered histories.

**L1 ordering.** After local Commit a separate lander can submit the
generation 0 statement for `(42,45]` even after the app exits. Compare
the [Inbox fixture](alignment/InboxTrace.t.sol) cases 24 and 25. Both land
42 from 40 first. Case 24 recovers at 42. The [Inbox](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L266-L302)
supplies generation 1 to the statement calculation, so the mock verifier
rejects the old statement. The checkpoint stays at 42. Case 25 lands 45
first. The [authorization for 42](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L501-L522)
then fails. The reverse check rejects eight altered histories.

These are two projections of the same model. Forge uses synthetic block
identities and a frozen statement. The client uses mock L1 and EL services.
No proof connects the client bytes to Forge. Holding the poll shows an
ordering allowed by the fixture. It gives no latency bound for
[RECOV-8-16](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L476)
and shows no signing after detection. For a separate comparison with
three validators, [vary the order of their polls](#who-commits-when-the-validators-stop-at-different-times).

### Replaying block 45 after a crash

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario CommitReplay --traces
python3 alignment/restart.py "$TLA2TOOLS_JAR" --traces
```

Compare **592** and **602**. The block is already decided. Both runs
interrupt the launcher after FinalizeBlock at step 36. The app store and
Comet state end at 44, while the EL and Comet block store have 45. Step
33 advances finalized L1 to block 69 with generation 1 at checkpoint 42.
The original anchor at 68 still describes generation 0. The app has yet
to poll. In 592 the poll stops the app with a pending result. In 602 the
same poll arrives after replay has persisted 45. Neither observer signs.

| First poll on the new app                  | Crash at 36 | Crash at 37 | Last durable app height, 36 / 37 |
| ------------------------------------------ | ----------- | ----------- | -------------------------------- |
| Recovery before the second launcher starts | 572         | 632         | 44 / 45                          |
| Recovery after branch selection            | 582         | 642         | 44 / 45                          |
| Recovery after the replay response         | 592         | 652         | 44 / 45                          |
| Recovery after the handshake               | 602         | 662         | 45 / 45                          |
| Stable generation before key selection     | 612         | 672         | 45 / 45                          |
| Stable generation after the handshake      | 622         | 682         | 45 / 45                          |

1. At step 38 the [driver](alignment/testdata/owner_test.go) kills and reaps the
   launcher and checks the retained block, seen commit, FilePV and both
   Comet databases. The [Rust fixture](alignment/handshake.rs) constructs a
   fresh app on the same files. [Startup alignment](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L50-L102)
   retains the durable app height. Trust, pending state and cached verdicts
   start empty. The old result serves only as a comparison.
2. At step 39 the replacement [selects its key](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L129-L177)
   before the [handshake chooses a replay path](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L416-L451).
   Only 612 and 672 have already matched checkpoint 42 at step 42.
   Both retain the original owner and select FilePV. The remaining boots
   that reach this step select the observer.
3. Step 40 checks the replayed app hash. At step 41 the handshake has
   [saved Comet state](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L306-L369).
   For a crash at 36, completed handshakes call the real app once for
   FinalizeBlock without a cached verdict and once for Commit. Mode 592
   reaches only FinalizeBlock. Modes 572 and 582 reach neither call.
   After a crash at 37 ABCI already committed 45 and Comet uses its saved
   response with zero calls to either method on the real app. The signing
   file stays unchanged. When an observer finishes the handshake,
   event 28 counts two status queries for cleanup and the first poll.
4. On recovery, step 29 releases the trust worker. The fixture checks the
   fatal exit, persisted evidence and refusal to reopen the app store.
   Step 30 checks launcher exit when a second launcher exists. Stable
   controls use step 42 instead. A late match does not change the key
   selected earlier in this handshake.

[Replay](Replay.tla) separates application persistence from Comet state
persistence. It also allows an unavailable landing record followed by a valid
retry (`NoReplayRetry`). The [projection](alignment/AdmissionTrace.tla)
compares 224 observations in 12 histories and rejects 20 altered histories.
The fixture kills the Go process and recreates the Rust app in a running
test server. It controls poll timing and uses mock L1 and EL services.
The replacement stops before `Node.Start`.

**First poll on a fresh worker.** The [server](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L253-L280)
prefers queued jobs when both branches are ready. The first timer tick
is due immediately. Two separate [worker controls](alignment/worker.rs)
restart the app and worker at the same two cuts with an empty request
queue and an immediate L1 response. Both halt on the initial tick and
preserve the original durable height. The paused clock distinguishes
the initial tick from the next one-second tick. The controlled handshake
runs do not establish which order occurs on a live restart, a shutdown
deadline or voting behavior after the handshake.

### Commit write failure and retry

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario CommitStorage --traces
python3 alignment/storage.py "$TLA2TOOLS_JAR" --traces
```

[CommitStorage](CommitStorage.cfg) uses the same decision, execution and
replay actions at 45 as CommitReplay. The fixture supplies one valid landing
at 42 with no recovery. [FinalizeBlock](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L43-L108)
advances the EL and sets the pending state. [Commit](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L342-L360)
saves it before taking it out of memory. The [Rust driver](alignment/storage.rs)
puts a directory at `state/tmp` for a single call and checks the precise
[create error](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/store.rs#L474-L511).

| Step     | Observation                                               | Info and disk | Pending | EL head |
| -------- | --------------------------------------------------------- | ------------- | ------- | ------- |
| 1        | Before FinalizeBlock                                      | 44            | None    | 44      |
| 2        | FinalizeBlock returns                                     | 44            | 45      | 45      |
| 3        | Commit fails before rename                                | 44            | 45      | 45      |
| 6 then 7 | Reopen before save, then Commit returns `NothingToCommit` | 44            | None    | 45      |
| 5        | Cold FinalizeBlock reproduces the original response       | 44            | 45      | 45      |
| 4        | Commit succeeds                                           | 45            | None    | 45      |
| 6 then 7 | Reopen after save, then Commit returns `NothingToCommit`  | 45            | None    | 45      |

[StorageTrace](alignment/StorageTrace.tla) projects seven schedules.
Modes 1–3 cover immediate success, direct retry and two failures followed
by a cold FinalizeBlock in the same app. Modes 4–6 reopen before saving,
varying the empty Commit, a second write failure during replay and a
cold FinalizeBlock before reopening. Mode 7 reopens after saving.
Each direction checks 40 observations. The reverse run also rejects
26 altered histories.

The model uses `Applied` for both Info and disk. The driver reads them
separately, compares full pending and saved states and checks the EL block
hash. It maps fixture heights 5 and 6 to 44 and 45. No failure sets fatal
evidence. A fresh app starts untrusted.

Steps 2 and 5 also record the [forkchoice update](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L363-L423).
The driver requires a single update to the executed block and, on cold
replay, a matching payload call before that update. The selected anchor
sets finalized to 42. Safe is 45 while trusted and zero after reopening,
even though the EL head stays at 45. The two forkchoice fields are zero
on other steps. The trace stops before a fresh
trust poll. It calls the app directly, with real files and mock L1 and
EL services. Reopening uses `App::new` and `align_startup`. No automatic
retry by a running server or CometBFT is assumed.

[StorageProgress](Replay.tla) requires eventual application after a write
error under weak fairness, at most two create failures and one restart.
The runs omit permanent storage loss, errors after rename, power loss
and independent recovery during these retries.

#### Launcher exit after a failed Commit

Run `python3 alignment/execution.py "$TLA2TOOLS_JAR" --traces` with the
[restart prerequisites](#compare-restart-decisions-with-the-app-and-launcher).
[WriteTrace](alignment/WriteTrace.tla) projects seven paths of CommitStorage
through the [ABCI worker](alignment/write.rs) and [launcher](alignment/testdata/write_test.go).
Only the mode, app restart choice, extra Commit probe and poll timing go from TLC to the client.

1. Comet stores the accepted block and seen commit at 45 with state at 44.
   The first `etna-comet start` runs the handshake. Info reports 44
   (event 1). FinalizeBlock reuses the cached verdict (2).
2. The same temporary file creation fails as in StorageTrace (3).
   The [worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L285-L309)
   returns the error to the [connection](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L382-L417)
   which closes before writing a reply. The driver requires a Commit
   transport error and exit code 1, then reopens both Comet databases
   (4). Comet still has state 44 and the response for 45. The ABCI worker
   still answers on a separate connection without fatal evidence.
3. The [stock client](https://github.com/cometbft/cometbft/blob/v0.40.1/abci/client/socket_client.go#L319-L328)
   queues a Flush after Commit. Its error alone cannot establish which
   reply was missing. Mode 3 adds a second failed write (9) after exit.
   A separate socket sends only Commit and must see EOF before the
   first response byte. This probe exercises the same server error path.
4. The replacement launcher calls `newNode` on the same home. Info again
   reports 44 (5). Modes 1 and 3 keep the pending state and trust. The other
   modes reopen the Rust app first, losing both. The mock EL retains 45 in
   both cases. The new FinalizeBlock (6) must reproduce the original
   request, response and pending state. Commit (7) saves 45. After the
   launcher returns from its handshake, the driver reopens Comet's
   databases again and checks state 45 and the original decision (8).

Read each row as `mode event app disk pending el fatal ready comet`.
Event 0 supplies `mode 0 cold probe refreshAfter 0 0 0 0`.
Mode 2 leaves trust pending throughout replay. Modes 4 through 7 schedule
a successful refresh (10) immediately after the corresponding event.
The worker checks both local hashes against the record for 42 at the
fixture's finalized L1 block 68. A refresh after exit (4) or after the
new Info (5) restores the safe hash to the head at replay execution.
A refresh after FinalizeBlock (6) or after Commit (7) comes too late for
that call, which sent a zero safe hash. The Rust test checks this call
directly. All four paths send head 45 and finalized 42.

The last column samples Comet state after each
Go process exits and is zero elsewhere. The trace uses stuttering steps
for observations outside the app model, including the exit barrier.
The driver checks actual process exit. TLC checks the ordering and
values of 61 observations in each direction and rejects 112 altered histories.

This exercises [RECOV-8-7](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L471)
during startup replay on a node without a validator key. This projection
omits the model's key eligibility at BeginReplay. The replacement
stops before consensus starts. The Rust test process stays alive and L1 and
EL are mocks. The harness calls the real refresh between requests at
controlled times. It does not measure when the [worker timer](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L253-L288)
will fire under load. The path is writable again when the next launcher starts.

### Retrying EL calls inside FinalizeBlock

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario ExecutionRetry --traces
python3 alignment/execution.py "$TLA2TOOLS_JAR" --traces
```

At height 45 CometBFT has decided the block. The app still reports 44.
[Execution](Execution.tla) splits the client's
[`settle` loop](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L362-L423)
into one transition per EL call. [RECOV-8-6a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L466)
requires waiting through transient failures. The choice of which method
to retry comes from the client. Every forkchoice update (FCU) keeps the
decided block as head and safe while trusted and the anchor's checkpoint
at 42 as finalized ([SYNC-9-3](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L521)).

| Modes | Input                                                         | Expected behavior                                                                                         |
| ----- | ------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| 1, 2  | Cached verdict or cleared cache                               | Start with FCU or send the payload first.                                                                 |
| 3, 4  | Evicted block or two FCU SYNCING replies                      | Send the payload again after each SYNCING reply.                                                          |
| 5–8   | Payload SYNCING or transport error, cold or after FCU SYNCING | Check parent 44 only on SYNCING, then retry the payload.                                                  |
| 9–11  | FCU transport error                                           | Read 45. Retry FCU for a missing or different block. An exact hash match completes execution immediately. |
| 12–14 | Mixed errors across calls                                     | Keep the retry sequence across method changes.                                                            |

[ExecutionTrace](alignment/ExecutionTrace.tla) exports a setup row
`mode 0 cold child first second 0 0 0`. Child values 0, 1 and 2 mean
absent, different and identical at 45. Reply codes 1–4 select FCU SYNCING,
payload SYNCING, payload transport error and FCU transport error. Zero
leaves the method unscripted. In mode 3 the mock loses the candidate
and produces SYNCING itself. The [Rust fixture](alignment/execution.rs)
receives only the setup, and supplies its own schedules in reverse.

Read subsequent rows as `mode event height safe finalized reported disk pending el`.
Events 1–3 record newPayload, FCU and a header read. Events 4 and 5 sample
Info, the saved state, the pending state and the EL after FinalizeBlock
and Commit. The last four fields go from `44 44 45 45` to `45 45 0 45`.
Unused fields are zero. Rust checks the actual hashes, the cold validation
read before the loop and the store during each backoff on a paused Tokio
clock. The model abstracts elapsed time. The 14 histories include 14
setup rows and 78 observations. TLC must reject 27 altered histories.

`EngineProgress` assumes at most two transient replies, responsive header
reads, a retained parent, working storage and fair internal work. This run
uses the real ABCI app with mock EL and L1 services. It omits persistent
outages, parent loss, definitive invalid replies and concurrent recovery.

### Losing a committed parent and reopening the app

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario ParentRecovery --traces
python3 alignment/execution.py "$TLA2TOOLS_JAR" --traces
```

[ParentRecovery](Parent.tla) follows the same decision and EL loop at 45.
The EL forgets the candidate, then newPayload returns SYNCING. The client's
[parent check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L106-L134)
distinguishes a missing block from an unanswered read under
[RECOV-8-6a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L466).

| Modes | Live parent read                    | Result                                                                                        |
| ----- | ----------------------------------- | --------------------------------------------------------------------------------------------- |
| 1, 2  | Matching hash or transport error    | Retry the payload and finish Commit at 45.                                                    |
| 3     | Different hash at 44                | Persist a safety halt. A fresh app refuses to open.                                           |
| 4–10  | No block at 44                      | Return ExecutionLost without fatal evidence or pending state. Reopen from the original store. |
| 11–17 | Transport error followed by absence | Retry first. Only the second read establishes loss.                                           |

Under [CONS-3.1-9](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L56),
the [startup scan](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L49-L104)
starts at the highest retained height no higher than the EL tip. The
durable tip (`Applied`) stays at 44 throughout alignment. The first Info
(`Resume.reported`) depends on the highest matching block **with state**.

| Mode   | EL at restart                       | First Info                                                                 |
| ------ | ----------------------------------- | -------------------------------------------------------------------------- |
| 4, 11  | Tip 43 with state                   | 43                                                                         |
| 5, 12  | Tip 43 without its historical state | 42 after checking both headers and states                                  |
| 6, 13  | Tip 42                              | 42 without probing 43                                                      |
| 7, 14  | Parent restored before startup      | 44                                                                         |
| 8, 15  | Empty                               | 44 after a sync FCU with zero safe and finalized hashes, then a fresh scan |
| 9, 16  | First header read unavailable       | 43 after retrying from the EL tip                                          |
| 10, 17 | Conflicting header at 43            | No Info. Persist a safety halt and refuse reopening.                       |

[ExecutionTrace](alignment/ExecutionTrace.tla) sends only mode, live
response and startup profile to the [Rust fixture](alignment/parent.rs).
The reverse pass uses the fixture's own schedules. The setup row is
`mode 0 answer profile 0 0 0 0 0`. In the subsequent rows the final field
records fatal evidence at app boundaries. Events 1–5 keep their meanings
above. Events 6–8 mark ExecutionLost, safety halt and refused reopening.
Events 9 and 10 observe the EL tip query and historical state lookup.
Event 11 samples Info after alignment. Rust compares the retained states
and hashes directly. The 17 histories have 157 observations after setup.
TLC must reject 30 altered histories.

This fixture assumes writable evidence storage, one alignment attempt
with bounded retries and eventual data availability in the backfill case.
The offline phase freezes the old launcher's last observation. The run
ends before any new trust poll, key installation or CometBFT replay.
It omits Go process exit, a live EL, permanent outages and repeated loss.

### Replaying the stored decision after parent loss

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario ParentReplay --traces
python3 alignment/execution.py "$TLA2TOOLS_JAR" --traces
```

The alignment command also needs the pinned launcher's Go toolchain,
cached modules and permission to bind loopback TCP ports. The
[replay fixture](alignment/resume.rs) reserves distinct ports for the
first restart and the restart after interruption. Neither reservation
accepts connections until the corresponding server starts.
[ParentReplay](ParentReplaySteps.tla) continues the six recoverable
layouts of ParentRecovery through two stock handshakes. Comet has stored
block 45 but still holds state and a FinalizeBlock response at 44. The
[ABCI worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L285-L306)
stops on ExecutionLost. Its replacement opens the same files and aligns
with the EL before a new connection can issue Info.

| Modes | Restart condition                      | Info | Blocks replayed by Comet |
| ----- | -------------------------------------- | ---- | ------------------------ |
| 1, 7  | EL through 43                          | 43   | 44, 45                   |
| 2, 8  | Header 43 without its historical state | 42   | 43, 44, 45               |
| 3, 9  | EL through 42                          | 42   | 43, 44, 45               |
| 4, 10 | Parent restored before opening         | 44   | 45                       |
| 5, 11 | Empty EL backfills through 44          | 44   | 45                       |
| 6, 12 | Startup read succeeds on retry         | 43   | 44, 45                   |

Modes 7–12 first get a transport error while checking the live parent.
The [stock handshaker](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L415-L541)
uses ExecCommitBlock through 44, then the block executor at 45. Read
`NoPrefixCommit` with `RedoHead` at 43 and `Applied` still at 44.
`Redo.blocks` records each block the app commits in this handshake. The original
disk tip stays at 44 until [Commit](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L342-L361)
persists 45 and advances the retention floor from 40 to 42. Comet saves
its new state after Commit. The second handshake replays zero blocks.

The [Go fixture](alignment/testdata/resume_test.go) builds the actual block IDs
and writes Comet's block and state stores through its default LevelDB
provider. Each handshake runs in a fresh Go test process. After each exit
the parent reopens both databases and compares the stored block, seen
commit, state and response against the original decision and the child's
observations. The [Rust fixture](alignment/resume.rs) checks full FinalizeBlock requests,
responses, pending states and retained AppState files against the initial
execution at 43–44 and a separate uninterrupted execution at 45. It also
checks cold payload import and forkchoice with an unknown safe head.
The model takes block identities as symbols. The fixture maps heights
3–6 to 42–45, uses one validator and a symbolic prefix part-set header.

Only mode, live reply and layout cross from TLC into the fixture.
The [projection](alignment/ExecutionTrace.tla) uses
`mode event app disk pending floor comet count`. Event 0 carries inputs.
At 1 the count is the number of live parent reads. Event 2 records the
first Info. Events 3 and 4 observe FinalizeBlock and Commit. Events 5
and 6 sample Comet state and its replay count at each handshake return.
A zero in the Comet column means unsampled. The 12 histories have 96
observations after setup. TLC must reject 23 altered histories.

The comparison uses the real ABCI socket and worker exit with mock EL
and L1 inputs. It assumes successful execution after alignment and
writable app storage. Trust polling stays off throughout the handshake.
The children call the stock handshaker directly. This path omits launcher
startup, signing, network consensus, another EL loss and an interrupted replay.

### Restarting an interrupted replay

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario ReplayRestart --traces
python3 alignment/execution.py "$TLA2TOOLS_JAR" --traces
```

Start with ParentReplay mode 3. The app has files through 44, the EL
holds 42 and Comet has block 45 with state at 44. The first handshake
starts at 42. Interrupt it just before sending Commit or after receiving
the reply. At the next start the EL either keeps the block it just
executed or loses that one block. The app reopens the same files and
[selects the highest retained state the EL still holds](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L54-L102)
under [CONS-3.1-9](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L56).

| Modes | Commit interrupted  | Next Info if EL keeps the block | Next Info if EL loses the block |
| ----- | ------------------- | ------------------------------- | ------------------------------- |
| 1–4   | 43, before or after | 43                              | 42                              |
| 5–8   | 44, before or after | 44                              | 43                              |
| 9–10  | 45, before          | 44                              | 44                              |
| 11–12 | 45, after           | 45                              | 44                              |

At 43 and 44 the original files already exist, so the app can resume
there even if this replay never sent Commit. At 45 the first successful
Commit writes a new file and raises the retention floor to 42.
Compare the last two modes. In both, Comet counts one replayed block.

- In mode 11, Info reports 45. Comet [uses its saved response](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L432-L459)
  without calling FinalizeBlock or Commit on the app.
- In mode 12, Info reports 44. The app executes 45 again. Its files
  still span 42 through 45, including while the new 45 is pending.

The [Go test](alignment/testdata/resume_test.go) interrupts the consensus
connection at Commit. When the handshaker returns the injected error,
the child reports its observations and exits without closing LevelDB.
The parent waits for that exit, checks the reopened databases and sends
a test-only Echo to the [Rust fixture](alignment/resume.rs). It drops
the old app and starts a fresh worker with an empty verdict cache and
no pending state. Separate Go processes open the same home for recovery
and the final handshake. The Rust test process survives. This covers one
controlled interruption with mock EL and L1, working storage and no trust
polling. It does not simulate power loss or establish filesystem durability.

Use the ParentReplay columns. Event 0 supplies only the mode, cut
height, whether Commit returned and whether the EL loses its tip. Event 7
samples the interrupted handshake before discarding the worker. Its
count excludes the interrupted call even if the app committed. The next
event 2 shows the new Info. Events 5 and 6 check recovery and a final
handshake with zero replay. The 12 paths have 152 observations after
setup. TLC must reject 36 altered histories.

### Restoring a lock across rounds

[WalReplay](WalReplay.tla) follows one **undecided** height.
FilePV remembers the last signed height, round and step. The consensus
write-ahead log (WAL) supplies the events that let a new process reconstruct
its lock. For this non-initial height, [stock replay](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L117-L140)
looks for the preceding height's end marker. When the marker is missing,
[startup logs the replay error and continues](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L338-L350).

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario WalReplay --traces
python3 comet/check.py
```

1. At 44/0, A and B prevote X and C prevotes nil. Only A observes
   the X quorum before its precommit step. A locks and precommits X.
   The peers precommit nil. Their mixed delivery with A's vote allows
   the round to end without a block decision.
2. A can proceed uninterrupted (`NoContinuousLock`) or restart once with
   the original stores. Restart clears the volatile lock. The shared
   launcher rechecks the checkpoint and owner. Replay either restores X
   from a complete suffix or leaves A unlocked (`NoMissingMarker`).
   `s.step[0]` retains the round-zero history. Read `w.vote` and
   `w.precommit` for the subsequent signing steps.
3. Round 1 supplies a complete valid proposal before A sees a new
   prevote quorum. The peers prevote that proposal. Follow the rows
   below with a different proposal Y.

| Replay at A    | A's power | A's prevote | Round-1 result under the selected delivery order                                                          |
| -------------- | --------- | ----------- | --------------------------------------------------------------------------------------------------------- |
| Restores X     | 2/6       | X           | Y gets exactly 4/6. A precommits nil and keeps X. The trace ends at this round boundary (`NoSplitRound`). |
| Restores X     | 2/8       | X           | Y gets 6/8. A releases X on the fresh quorum (`NoUnlock`), locks Y and precommits it (`NoFreshPol`).      |
| Missing marker | 2/8       | Y           | The vote departs from X before any new quorum. The affected share is below one third (`NoBelowThird`).    |
| Missing marker | 2/6       | Y           | The affected share reaches one third, outside the finality assumption (`NoAtThird`).                      |

The [prevote rule](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1382-L1390) uses the lock when present.
A [newer quorum](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2306-L2327) can then release it before
[precommit](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1545-L1581). This explains why looking only
at the last precommit would misclassify the second row. Conversely, if
the proposal repeats X, even a missing marker can lead to another vote
for X (`NoSameBlock`).

Under [LIMIT-12-37](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L681), count voters who depart from their
locks toward the [strict Byzantine power limit](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L14) for that
height. Here only A can depart and there is no other faulty power.
The model classifies the observed vote. It does not infer a fault from
a missing marker alone. There is no block commit at 44/0, so none of
these paths shows two conflicting commits.

**Delivery assumptions.** B represents multiple unit voters. At 44/0,
the weights of A, B and C are (2, 3, 1) or (2, 5, 1). For example, a
peer can see A, two B units and C in the first case or A, three B units
and C in the second. This gives 5/6 or 6/8 votes in total, yet only
4/6 or 5/8 for X. The peer times out and precommits nil. These peer
views, the availability of the prior votes after restart and the valid
round-1 proposal are inputs. The model delivers the peers' round-1
precommits after A's local step. It stops before round 2.

**Stock control.** [The Go test](comet/testdata/wal_test.go) uses the independent
committee history below at 142/0. It writes consensus inputs to a real
WAL, obtains a signed precommit for X and reloads FilePV into a fresh
consensus state. With and without the height-141 marker it calls
`catchupReplay`, verifies that the signing file is unchanged, then
supplies round 1 and a different proposal. It verifies A's signed
prevote for X or Y respectively. The peers then supply a fresh quorum
for Y. At the synchronous [ValidBlock event](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2306-L2354)
A holds no lock and its last signature is still the prevote. A then
locks and precommits Y on both paths.

**What did consensus request during replay?** The retained suffix
contains the proposal and enough peer prevotes for X. The file already
holds a precommit. The proposal first prompts an earlier-step request.
FilePV rejects it. Once the quorum restores X, FilePV returns the saved
precommit. A callback checks the lock and the unchanged signing file
on each request. The test then inspects the queue before removing the vote.

| Step | With the marker                                                                  | Without the marker          |
| ---: | -------------------------------------------------------------------------------- | --------------------------- |
|    1 | Lock X and save the round-0 precommit.                                           | Same.                       |
|    2 | No lock yet. FilePV refuses the round-0 prevote.                                 | No request.                 |
|    3 | Lock X. FilePV returns the original precommit.                                   | No request.                 |
|    4 | Exactly one local vote is queued, matching the original timestamp and signature. | No lock and an empty queue. |
|    5 | Prevote X at round 1.                                                            | Prevote Y at round 1.       |
|    6 | Unlock on a new quorum for Y.                                                    | Still unlocked.             |
|    7 | Lock Y and precommit it.                                                         | Same.                       |

[`restart.py`](alignment/restart.py) compares both stock histories with
[WalTrace](alignment/WalTrace.tla) and asks TLC to reproduce the same
12 observations and reject 22 altered histories. Read
`mode step lock vote precommit request reply queued`. Mode 1 retains
the marker. Mode 2 lacks it and skips steps 2 and 3. The lock and
round-1 votes use 0 for none, 1 for X and 2 for Y. Requests 1 and 2
are the round-0 prevote and precommit. Replies 1 and 2 mean a saved vote
and a refusal. Zero marks no request or reply. The final field counts
votes waiting in the local queue at the observation. It cannot establish
delivery to a peer.

**Does a temporary signing service refusal change this result?** Use
the [later launcher](COVERAGE.md#restart-comparison-after-the-signer-change)
and its cached dependencies.

```sh
python3 alignment/key_retry.py "$TLA2TOOLS_JAR" --wal --traces
```

The extra test uses a fresh copy of the checksum-checked CometBFT module.
It adds the consensus test helpers there and compiles the same committee
fixture in the launcher's test package. Only WAL replay uses the
[local KMS fixture](alignment/testdata/wal_service_test.go). With the
marker, one signing request supplies the extension. Refusing that request
once takes the count to two. During the wait the test checks X is locked,
the file is unchanged and the queue is empty. The caller discards the
extension signature before enqueueing the vote. Without the marker there
are no signing calls. The pause is internal to step 3. The forward run
uses the available service, the reverse run enables the refusal, and
the public histories must agree.

The stock fixture supplies the marker condition, round change and peer
votes. It maps 142 to 44 by the local decision and quorum conditions.
A has strictly less than one third of the power and its peers alone
have a quorum. The exact committee, round-zero vote deliveries and
physical heights differ from the model. The control omits the split
round, block decision, live restart, sync and WAL pruning.

### Recovery at a fixed checkpoint

In [RecoveryGeneration](Recovery.tla), A has applied 43 or 44 and L1
still has checkpoint 41. The generation can change without a landing.
A local finalized L1 observation stops the old process, including during
a restart (`NoQuietRecovery`, `NoSupersededRestart`). A proposal showing a
newer generation is rejected. A decided block showing it causes a safety
halt. The proposal trace stops at rejection until operator intervention.
See [RECOV-8-14 through 16](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L475-L476).

An operator may install the new generation with the [fixed genesis and
fallback keys](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L511-L516) from the recovery block R.
The new process discards the unsettled suffix and starts untrusted.
At 41, A compares its local EL hash. It has no CometBFT block there in
the new chain. The [retained slot 257 record](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L268-L309)
must still agree with both hashes in the authenticated recovery data.
Compare `NoStartMatch` with `NoStartMismatch` and `NoStartCometMismatch`.

The first new block at 42 anchors to R (L1 height 102). A alone has
power at 42 and 43. Each full chain ID has its own signing state.
`NoDomainRetry` checks the launcher's choice of domain. In
`NoBothDomains` the old and new files both retain a precommit at 44.

#### Can a new generation trust the retained landing?

Run `python3 alignment/generation.py "$TLA2TOOLS_JAR" --traces`. Before the
separate staking comparison this command checks the `RecoveryGeneration`
suffix from installation through the first new commit.

[RecoveredTrace](alignment/RecoveredTrace.tla) follows the poll branch of
the shared model, keeping the checkpoint fixed at 41. The
[ABCI fixture](alignment/recovered.rs) uses a
[test helper](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/init.rs#L157-L172)
to install the start at height 6 and invoke `InitChain` directly.
The initial state and the latest L1 view have the
same checkpoint. Only the later view's retained EL or Comet word varies.
Each case runs directly and after a missing record read.

| Step        | Observation                                                                                                                   |
| ----------- | ----------------------------------------------------------------------------------------------------------------------------- |
| 1           | Installation starts generation 1 at height 6 without a trust target.                                                          |
| 2, optional | The read at L1 block 120 is unavailable. The target remains 6 and the app waits.                                              |
| 3           | Both hashes match in mode 1. In modes 2 and 3 the EL or Comet word differs, respectively. The app halts and saves the reason. |
| 4, mode 1   | The app accepts and commits block 7. The worker still trusts checkpoint 6.                                                    |

Each row reports mode, step, generation, persisted height, target height
(0 before the poll), retained Comet hash match, readiness, fatal evidence
and result. Results 1 through 5 mean installed, waiting, matched, halted
and committed. The comparison checks the stored state after every step.
It maps the model's revocation to fatal evidence in the app. The model
does not represent the file write itself.

The Rust test asserts that the worker has no target after installation.
The shared model already has `c.final = Origin` at that point. The
projection uses 0 for the unpolled worker, so it cannot establish when
the app publishes the target. The driver requests a commit only after a
match. It does not test whether ABCI would reject an earlier commit.

Each direction uses the same six schedules and 17 observations. The
reverse run checks 49 altered histories. The fixture uses a mock EL and
L1. Its first new block anchors at L1 block 120, after recovery at 100.
The model uses the recovery block itself. The projection compares the
retained height and trust decision. It omits the exact anchor number,
old process exit, operator installation procedure and signing files.

## How does a new network reach its first commit?

```sh
python3 alignment/startup.py "$TLA2TOOLS_JAR" --traces
```

Start with modes 7 and 8. A new node first sees finalized L1 block 65.
The Inbox wrote generation zero at 64. Mode 8 changes the current
fallback list at 65. The generation record still names the original list.

| Observation                                | Unchanged list     | Replaced list         |
| ------------------------------------------ | ------------------ | --------------------- |
| L1 block used to fetch the generation keys | 65                 | 64                    |
| Anchor installed with the start            | 64                 | 64                    |
| Genesis validators, each at power 1        | Original           | Original              |
| Anchor after committing block 1            | 65                 | 65                    |
| Stored lists for blocks 2 and 3            | Original, original | Original, replacement |

[The Rust test](alignment/startup.rs) observes the exact L1 call hash,
the published `genesis.json`, the app store and ABCI replies. The two lists
have disjoint keys. A candidate cannot qualify at this minimum stake.
Compare the [generation read](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/generation.rs#L108-L135)
with the selection for H+2. Mode 9 changes the list across a reopen before
the first commit. Compare the stored schedule with the actual
`FinalizeBlock` reply. A change removes the three old keys at power
zero and adds the three replacements at power one. An unchanged list
needs no updates. Votes at heights 2 and 3 are outside this test.

[LaunchTrace](alignment/LaunchTrace.tla) uses the `StateSync` origin
case for the shared `Start` and `GenesisReplay` actions. Its local observations
start at S = 0. The first ABCI block runs through PrepareProposal,
ProcessProposal, FinalizeBlock and Commit with no simulated consensus rounds.
The [runner](alignment/startup.py) checks the same nine input schedules in
both directions. The Rust fixture and TLC each select them separately.
The printed rows include the following events.

- Steps 1 and 2 sample one `try_start` attempt with no Inbox at 62 or an unwritten
  start at 63. L1 block 64 is available but still unfinalized. Step 3 supplies
  a different local EL block. Waiting and refusal both leave the store empty.
- Steps 4 and 5 open a fresh store at 64 and 65 respectively. Step 6 reopens
  the same disk state. During the first delayed EL call the published directory
  is absent and the original genesis survives. The same `App::open` call
  republishes the document without a bootstrap file.
- Step 7 requests the wrong initial height. Step 8 repeats the correct
  `InitChain` before or after step 9, the first commit. Before that commit
  `Info` gives height zero and an empty hash, while `InitChain` returns the
  start hash. Afterward `Info` reports height one with its actual EL hash
  and the same `InitChain` returns `AlreadyInitialized`.

Outcomes 1 through 7 mean wait, refusal, open, accepted initialization,
genesis mismatch, commit and already initialized. Hash tags 0, 1 and 2 mean
absent, start and first commit. The last five columns identify the generation
key lookup during a successful open (zero if none), the next two signing
lists (0 absent, 1 original, 2 replacement), the number of validator updates
and the BFT time of the first block. That proposal uses the generation's
`genesis_time` at L1 block 64, even when the anchor at 65 supplies a later
timestamp for the EL block.

These are fresh app instances with real temporary files and controlled L1
and EL responses. The test omits the deployment transactions, elapsed retry
time, a switch from Unzen and the CometBFT process. Compare the
[network join](#join-and-restart-a-non-voting-full-node) for the latter.

### Which height does the first Etna vote sign after Unzen?

```sh
python3 alignment/unzen_start.py "$TLA2TOOLS_JAR" --traces
```

[UnzenStartTrace](alignment/UnzenStartTrace.tla) sets the last Unzen
block S to 120. The [Rust app](alignment/unzen_start.rs) starts with
a lagging EL (`lag = 1`) or a preconfirmation at 121 that must give
way to the first Etna block. `advance` allows the finalized L1 reading
to move from 64 to 65 between two trust checks. TLC selects 00 and 11. Rust selects 01 and 10.

- At events 1–2 the lagging EL first catches up to S if needed. The
  app publishes generation zero with an anchor at 64 and Comet initial
  height 121. The [launcher check](alignment/testdata/unzen_start_test.go)
  still makes the key wait (`gate = 1`).
- At event 3 the first implementation slot read fails temporarily.
  At event 4 both reads at S succeed and the record matches. The
  launcher can release the key (`gate = 2`). A zero gate means the
  test did not query it at this event.
- At event 5 the stock handshaker sees ABCI Info at height zero with
  no committed app hash. InitChain supplies S's hash while Comet still
  has no block. At event 6 FilePV records the prevote for 121. Event 7
  commits 121 and replaces the preconfirmation if present. Only event 8,
  the commit at 122, confirms the precommit for 121.
- Restart only the app. Events 9 and 10 repeat the wait and match.
  The persisted signing height stays at 122.

The check runs the CometBFT handshaker and block executor with a real
ABCI connection and a file signer. The fixture controls L1, EL and
round-zero delivery. It omits deployment and the live Unzen migration.

### Can one execution client cross the switch and the first landing?

Use the [local devnet prerequisites](#repeat-the-checkpoint-sequence-on-a-local-devnet)
and the [contract fixtures](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/lander/tests/switch.rs#L19-L49).

```sh
python3 alignment/live_switch.py "$TLA2TOOLS_JAR" --traces
```

Read [the switch requirements](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L545-L550)
beside [the model](alignment/LiveSwitchTrace.tla) and
[the observations](alignment/live_switch.rs).
The three inputs are the last Unzen height S (1 or 2), whether to add
a preconfirmation above S, and whether to restart before the first
Etna landing becomes final. TLC supplies 101, 110, 200 and 211.
Rust chooses 100, 111, 201 and 210. Each case gets fresh contracts,
one validator, a two-block unsettled limit and one EL.

Before building the Unzen blocks, the fixture sets the cutoff and
reads both Inboxes to check [the common switch time](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SWITCH.md#L9).
The ABCI client and EL use that same time. In a temporary source copy,
[the runner](alignment/live_switch.py) passes the fork time to the EL,
enables Engine RPC types and exposes the test RPC helpers. It uses
the proxy implementation addresses from the pinned devnet allocation
in place of the stock L1 fixture's placeholders.

[The EL driver](alignment/unzen_el.rs) builds Unzen blocks with an
anchor transaction through Engine V2. After the switch the ABCI client
drives that same EL. Check the implementation slots and their proofs
against the state root at S, including after S leaves the tip.

| Event | Latest / finalized checkpoint | What to check                                                                                                                    |
| ----- | ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| 1     | 0 / 0                         | The forwarded checkpoint alone cannot start Etna.                                                                                |
| 2     | S / 0                         | `setEtnaGenesis` has succeeded. The start links to itself with an empty Comet hash.                                              |
| 3     | S / S                         | The app can now derive Comet genesis with initial height S+1. The EL may still have an extra Unzen block.                        |
| 4     | S / S                         | The first Etna block extends S. Any earlier block at S+1 has been replaced. S+2 confirms the first precommit.                    |
| 5     | S+2 / S                       | The lander publishes (S, S+2]. The running validator remains at S+2 with trust at S.                                             |
| 6     | S+2 / S or S+2                | Stop Comet and ABCI. Advance L1 by one block for an early restart or four for a late one. The EL and signing file stay in place. |
| 7     | S+2 / S                       | Only the early restart sees this state. Match S at a newer L1 block.                                                             |
| 8     | S+2 / S+2                     | Both schedules reach S+4, with trust and EL finality at S+2. Check the stored EL and Comet hashes and the original S record.     |

At events 1 and 2 the runner requires
[`StartNotWritten`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/generation.rs#L147-L185).
At 7 and 8 the worker must identify a finalized L1 block newer than
the one seen while stopped. The `renewed` column distinguishes those
observations even when the L2 checkpoint did not change.
[Read the historical record](alignment/join_landing.rs) at that L1
hash. A later landing can never use a parent below S.
The five running-client columns from `head` through `confirmed`
are zero when there is no running sample.

In the shared pressure window, height 40 represents S. The model
exposes the write and finality of S separately before using the window.
It samples the first Etna decision at its successor. The
[earlier comparison](#which-height-does-the-first-etna-vote-sign-after-unzen)
covers the intermediate handshake and individual signing steps.

The Etna Inbox, SignalService, EL, ABCI and CometBFT all run locally.
A fixture supplies the finalized Unzen tip and forwards its checkpoint.
A test verifier checks the prepared statement. The comparison omits
Unzen proposal derivation, proof generation, the live upgrade of L2
proxies, the governance procedure and a multi-validator migration.

## Joining at a landed checkpoint

[StateSync](StateSync.tla) models [Etna §5.4](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L263-L279).
Start with `NoHaltedTip`. The joining node has an empty application
store. The peer has **no block above 41**. Compare these heights with
`NoEarlyRoot`, where the checkpoint the EL imported is older than the
latest finalized landing.

| Field                              | Meaning                                 | Halted tip | Older import |
| ---------------------------------- | --------------------------------------- | ---------: | -----------: |
| `inbox.start`                      | Fixed generation start `o`              |         31 |           29 |
| `boot.head`                        | Installed EL head `s` at startup        |         41 |           39 |
| `boot.root.height`                 | CometBFT trust height from finalized L1 |         41 |           39 |
| Initial `boot.prefix` after import | App and offline CometBFT base `s − 2`   |         39 |           37 |
| `c.final.height`                   | Latest target for trust                 |         41 | 41 → 42 → 43 |

1. [Rust startup](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L280-L440)
   follows the parent links from the latest finalized checkpoint. An
   existing record outside that path cannot authenticate the import.
   Compare EL backfill in `NoSkippedImport`, a missing record on the path
   in `NoMissingRecord` and a lagging L1 view in `NoAheadOfL1`.
   With the EL at 41, a landing can extend the Inbox to 41 while
   finalized L1 still says 40 (`NoAheadIncluded`). The app stays empty.
   Finality enables the next successful poll (`NoAheadRepoll`). With
   that poll, good headers and matching records the node can catch up
   and authenticate 41 (`NoAheadReady`). The model allows external
   inputs, including the poll, to remain absent indefinitely.
2. If the latest checkpoint is at most two blocks above `o`, replay from
   genesis without publishing a bootstrap root. At `o + 3` the first
   offline base is `o + 1`. If the EL is still at `o + 2` and a later
   checkpoint has landed, sync to it first (`NoShallowSync`).
   At the initial switch, the [landing record](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/l1/layout.rs#L65-L72)
   points to itself, with generation and Comet hash both zero. Compare
   `NoAtOrigin` and `NoBadOrigin`. A recovery start retains the earlier
   generation's record. Neither start has a local Comet block in the new
   generation. The model represents the switch check by the expected
   genesis EL hash.
3. For a landed start the app authenticates the imported EL hash and
   derives the base state and the set for `s` locally. The fixture keeps
   the linked headers from `o` through `s` and requires state at `s − 2`.
   Bad local inputs cause refusal. An unavailable read can wait indefinitely.
4. The [Go launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint/bootstrap.go#L36-L101)
   sets the light client's trust period to the maximum duration. Stock
   CometBFT authenticates `s` against the landed Comet hash, walks
   back to `s − 2` and verifies `s − 1` forward with its commit.
   Header **s − 1** carries **ELHash(s − 2)**. Compare `NoBadCommit`,
   `NoBadFirstLink`, `NoBadSecondLink` and `NoBadAppHash`.
   The launcher builds both databases in a staging directory and compares
   the full consensus parameters with genesis. The header commits only
   the block byte and gas limits. A mismatch stops installation
   (`NoParamReject`). On success the launcher installs `state.db` first,
   then `blockstore.db`.
5. Replay `s − 1` and `s` separately. The three entries in `boot.first`
   name the heights of the parent commit, current set and next set.
   An older import continues through 40 and 41 one commit at a time.
   With advancing peers the shared transitions then apply 42 and 43.
   A new session must match the latest finalized target before key admission.

### Interruptions and trust

The app's [stored trust root](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/store.rs#L248-L259)
contains the base height and EL hash at `s − 2`, plus the trust height
and Comet hash at `s`. The model also remembers the finalized L1 read
(`boot.root.pin`) and the EL hash at `s` (`boot.root.el`) to identify
the original observation. These two fields exist only in the model.
At restart the
app [checks the generation](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L219-L278)
again. `boot.session` can advance while `boot.root.pin` stays fixed.
`boot.published` tracks the file offered at startup. A commit does not
rewrite that file in a running process.

| Last completed step before interruption                          | Next start                                             | Witness                           |
| ---------------------------------------------------------------- | ------------------------------------------------------ | --------------------------------- |
| State or seen commit written at the base                         | Rebuild both stores                                    | `NoRebootstrap`, `NoCommitRetry`  |
| Only state.db installed in the live home                         | Rebuild both stores                                    | `NoHalfInstall`                   |
| Both stores installed or offline height consumed, no block saved | Bootstrap again                                        | `NoReadyRetry`, `NoConsumedRetry` |
| Block `s − 1` saved before app commit                            | Keep both stores and replay the block in the handshake | `NoBlockReplay`                   |
| App committed `s − 1`                                            | Resume without publishing the root                     | `NoPostCommitRestart`             |

In `NoCatchUpFence`, A has a saved prevote at 44 and lost its original
consensus stores. Its signing history lives separately. In `NoFenceLift`,
B alone has a quorum and A commits 44 before it can use the key again.
Compare a stale generation refused at restart (`NoSupersededImport`),
detection during catch-up (`NoSyncRecovery`) and at admission
(`NoLateGeneration`). The older import schedules admission after 43.

In `NoPendingAdmission` the latest target advances to 43 while A is an
observer. In `NoMovingTarget` the same comparison is pending after key
installation. A reports itself untrusted and can still precommit.
In `NoJoinedConflict` a confirmed conflict revokes trust after the prevote.
StateSync assumes signing stops at this step. See
[SYNC-9-5 through SYNC-9-10](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522-L524)
and the [two-process shutdown schedules](#votes-between-abci-disconnect-and-launcher-exit).

### Compare startup with the app, launcher and CometBFT

Use the [restart prerequisites](#compare-restart-decisions-with-the-app-and-launcher)
and run these checks from this directory.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario StateSync --traces
python3 check.py "$TLA2TOOLS_JAR" --scenario JoinRefresh --traces
python3 alignment/sync.py "$TLA2TOOLS_JAR" --traces
```

[The runner](alignment/sync.py) stages the Rust and Go fixtures in an
archive of the same commit as the other alignment checks. Use
`--revision <commit>` for a compatible revision. TLC exports mode and
step sequences to drive each client. The reverse run takes the fixtures'
own schedules, constrains shared `Next` to observed prefixes and requires
a complete match. L2 heights in these projections are relative to `o`.

| Projection                                                          | Histories each way | Observations per direction | Rejected controls |
| ------------------------------------------------------------------- | -----------------: | -------------------------: | ----------------: |
| [StartTrace](alignment/StartTrace.tla)                              |                 14 |                         21 |                25 |
| [SyncTrace](alignment/SyncTrace.tla)                                |                  5 |                         26 |                17 |
| [SyncTrace at a halted tip](#trust-before-the-first-poll)           |                  2 |                         13 |                16 |
| [JoinRefresh](#trust-between-commits)                               |                 79 |                        811 |               671 |
| [JoinRefresh with CometBFT](#replay-through-the-cometbft-handshake) |                 79 |                        811 |               934 |

[Startup decisions](alignment/boundaries.rs) report `mode step el latest result base root`.
Modes 11–23 use `try_start` and report 1 for genesis, 2 for a landed start,
3 for EL sync, 4 for waiting for L1 and 5 for refusal. Base and root are zero unless
a landed start was selected. Modes 11–14 use offsets 0 through 3. Modes
15–16 retry after the mock EL supplies the requested chain. Modes 17–20
cover L1 lag, missing base state, a missing header and a wrong EL hash.
Modes 21–22 follow an older checkpoint with and without its record.
Modes 11 and 23 add a second step after `InitChain`. The app refreshes
trust at the original switch and reports ready (6) or a safety halt
on a nonzero Comet hash (7). The Rust fixtures start at height zero.
Only the model varies the absolute start height.

Mode 17 keeps the same app and imported EL at 10. First the latest
checkpoint is 9. The mock L1 then includes 10 and finally marks that
same block finalized. The three calls to [`try_start`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L335-L398)
see L2 checkpoint heights 9, 9 and 10 on finalized L1. The test checks the L1
reads and reopens each pinned Inbox view. Only the last call looks
up the landing at 10 and selects base 8. These are decisions before
installation. The full-node check below observes publication.

Mode 24 calls `App::open` twice on the same empty store at a landed tip.
First the mock EL returns a malformed staking snapshot during installation.
The app refuses startup (5) without saving state, publishing a start or
recording fatal evidence (`NoSourceRefusal`). With corrected input the
next start installs base 8 and publishes trust height 10 (2). The app
still needs to catch up before reporting ready (`NoCorrectedStart`).
The retry is an external choice. The model imposes no repair deadline.

[The socket fixture](alignment/sync.rs) and [Go driver](alignment/testdata/sync_test.go)
report `mode step head root offline phase target pin installed`. The
app's [trust phase](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L77-L88)
is 0 while acquiring, 1 while catching up and 2 when ready. The L2
target and its finalized L1 block (`pin`) are zero before the first
observation. The first observed L1 block is numbered 1. The final
column counts live databases. Zero means an empty home, one means
only `state.db` and two means both databases. Modes 1–5 compare the
uninterrupted case with four interrupted runs. All use a checkpoint
older than the stock default trust period.

| Step | Observation                                                                                                                                                             |
| ---- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1    | Rust opens the empty app store. ABCI Info reports 8 and the published trust height is 10.                                                                               |
| 2    | Go reads the actual publication and bootstraps the stopped home. The offline marker is 8.                                                                               |
| 3    | Stock startup consumes the marker. The app has committed 9 and remains untrusted.                                                                                       |
| 4    | The app commits 10 and refreshes trust against finalized L1.                                                                                                            |
| 5    | Reopen after bootstrap in mode 2, after saving 9 in mode 3, after committing 9 in mode 4, or with only state.db installed in mode 5. Mode 4 removes the published root. |
| 6    | Reconstruct the interrupted installation. The live state database holds the offline marker at 8 and the block store is still in staging.                                |

Mode 2 repeats step 2. Mode 3 lets the stock handshake alone commit 9.
The other deliveries use the stock block executor with a live ABCI
socket. The test reads back the persisted Comet state and seen commit.
In mode 1 a separate control changes only the first RPC server's
`Evidence.MaxAgeNumBlocks`. The real launcher must refuse the parameters
without installing either database, then succeed with the original RPC
servers in the same home.

In mode 5 the driver moves the closed block store back into the staging
directory to reproduce the layout between the two renames. It reads the
seen commit there, since opening an absent live block store would create
it. On reopening the app, the marker is still 8 and the published trust
height is 10. Step 2 must replace the live state directory and install
both databases before any block replay. This exercises restart from the
intermediate layout without killing the process during a rename.

The driver calls the launcher's publication, genesis and bootstrap
functions directly and schedules the deliveries. It does not run the
launcher's complete `newNode` sequence. The Rust fixture uses
`Store::volatile` and reopens the saved files without testing power loss.
The EL and L1 are mocks. Two loopback RPC endpoints share a one-validator
history for 8–10 with a symbolic Comet parent at 7. The test uses
`node.NewNode` without starting P2P. It does not establish peer
availability, block discovery or network progress. TLC treats header
verification and signer sets symbolically. It covers one interruption
and assumes successful replay once the requisite input is available.
The client test exercises the actual trust period and header checks.

#### Trust before the first poll

Modes 6 and 7 run the same first four steps under `HaltedJoin`. Leave
the L2 tip at 10, advance finalized L1 by one block with unchanged
Inbox state, and reopen the app and both Comet stores. The Go driver
queries `/status` after the handshake and before any trust refresh.

| Step | Observation                                                                | Phase | Target | Pin |
| ---: | -------------------------------------------------------------------------- | ----: | -----: | --: |
|    4 | The first process matched the tip.                                         |     2 |     10 |   1 |
|    5 | The new process has withdrawn the start file and has no match.             |     0 |      0 |   0 |
|    7 | Only in mode 7, the Inbox is available but the landing record RPC fails.   |     1 |     10 |   2 |
|    8 | The app matches the tip on its first read in mode 6 or on retry in mode 7. |     2 |     10 |   2 |

The head stays at 10 even during `catching_up`. A missing record alone
can account for that phase. [SyncTrace](alignment/SyncTrace.tla) samples a
stutter for the unavailable response. The successful read must take
`ReadRecord`. The Rust fixture checks each [record request](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L265-L280)
at the second L1 block and compares the returned target with the L1
header, saved EL hash and Comet block ID. Before startup it derives
the expected bootstrap root from the imported EL at 8 and the peer's
Comet block ID at 10. After each Commit, Info and Echo it checks the
saved trust root against that expectation, including the base hash from
the imported EL. The check continues after the bootstrap file disappears.
The fixture schedules polls explicitly and makes no claim about the
duration of a real retry.

#### Trust between commits

A node that imports block 8 can report ready at 8 only if that is the
latest checkpoint its trust worker has observed and both block hashes
match the committed chain.
If the first poll already sees 10, even a successful match of the
bootstrap data at 8 leaves the app waiting.

[JoinRefresh](JoinRefresh.cfg) starts with the EL at 8 and landings at
8 and 10. The app installs the state at 6 and commits 7 through 10
individually. The bootstrap root stays at 8. The latest finalized
checkpoint (`c.final`) can advance independently of the worker's last
successful observation (`boot.observed`). Both fields name an L2 height,
its EL hash and an L1 block. L1 blocks 100 and 101 prove heights 8
then 10, or both prove 10.

The worker may learn the new checkpoint before it can read the complete
record (`boot.record`). A higher checkpoint requires its own record.
Within this generation a later L1 block showing the same height and hash
preserves an authenticated record. `CompareRecord` compares that record
with local history. The model keeps the record's original L1 block in
`c.matched` to track its source. The client stores the matched height.

[AncestorTrace](alignment/AncestorTrace.tla) selects action schedules
from this scenario. Each row reports `mode step head floor root phase target record pin published`.
The `floor` and `root` columns come from the persisted trust root.
Here `height` is the app base (6) and `trust_height` is the imported
checkpoint (8). The client no longer reports the floor in `/status`.
The `published` column reads the checkpoint height from the startup file
or reports zero when the file is absent.
The `record` bit tells whether the observed target holds a Comet block ID.
The `pin` is the L1 block in the status target or zero before observation.
Read step 1 as opening the app, 2 as one commit, 3 as one poll with a
record and 4 as a poll that sees the checkpoint but lacks the record.
Step 5 advances L1 finality without polling. Step 6 makes the finalized
height unavailable. Step 7 polls just before the retry deadline. Step 8
reaches the deadline without making a request. Steps 9 and 10 provide
an older response to the first finalized-number query in a poll. Step 9
returns L1 block 100 and step 10 returns the genesis view at 99.
The L1 chain itself stays at 101 in those two steps. Step 11 reopens
the app over the same store between commits or at the tip. It can repeat
even before the new session's first trust poll.
At steps 12 and 13 L1 advances from block 100 to 101 while the app is
waiting for a proof at 100. Step 12 returns the record. Step 13 reports
that the record at 100 is unavailable.
Step 14 runs `FinalizeBlock` and leaves its result pending. Step 15
commits that result. Reopening at step 11 instead discards it. A single step 2 still covers both requests when
there is no observation between them.

| Modes | Finalized checkpoint at startup | What the app reports                                                                                                                          |
| ----- | ------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| 8–10  | 10                              | The first poll occurs at 6, 8 or 10. Even after committing 10 the app needs a successful comparison.                                          |
| 11–12 | 8                               | The app matches 8. A poll after finality advances sees 10 but lacks its record. The app waits even when it already holds block 10.            |
| 13–14 | 8                               | A complete poll can move directly from ready at 8 to ready at 10 if 10 is already committed. Otherwise the app waits for 10 and another poll. |
| 15    | 8                               | Failure to learn the finalized height preserves the match at 8. The next request after the retry delay observes 10.                           |
| 16–17 | 8                               | The same failure while catching up or acquiring permits an immediate retry.                                                                   |
| 18–19 | 8                               | Replay or L1 finality advances during the delay. The app still serves its previous result until it polls again.                               |
| 20    | 10                              | The worker reads the record at 100 before replay reaches 10. It keeps the record through the update to 101 and matches it after replay.       |
| 21    | 10                              | A ready node stays ready when the next poll confirms 10 at 101.                                                                               |
| 22–23 | 10                              | The record read fails at 100. The worker requests the record at 101 and may have to retry there.                                              |
| 24    | 10                              | A failure delays the same-height update. The status pin changes only on the next poll after expiry.                                           |
| 25    | 10                              | The first poll happens after finality advances. It reads the record at 101.                                                                   |
| 26–27 | 10                              | The first poll sees 8. The app matches 8 only after committing through 8 and comparing both hashes.                                           |
| 28–29 | 10                              | Having observed 101, the app keeps 10 as its target when a poll returns 100, even with the record missing. The next poll can run immediately. |
| 30    | 10                              | A ready node keeps its match at 10 and delays the next poll after the old response.                                                           |
| 31    | 10                              | The first poll comes at head 10. It matches the retained state at 8. A later poll matches 10.                                                 |
| 32    | 10                              | Once the worker learns of 10, a lagging reply cannot restore the old match at 8.                                                              |
| 33    | 10                              | A second lagging response at expiry starts a second delay.                                                                                    |
| 34–35 | 10                              | The genesis checkpoint is below the imported root. The app keeps acquiring until it can authenticate 10 or 8.                                 |
| 36–37 | 10                              | A restart at 6 republishes the root. A restart at 7 omits the file and waits for a fresh observation even after committing 8.                 |
| 38–39 | 8                               | The app restarts at 8 before L1 advances or at 9 after it advances. The first new poll observes 8 or 10 respectively.                         |
| 40–41 | 10 or 8                         | Restart clears a match at 10 or a retry delay at 8. Both new sessions read 10 on their first poll.                                            |
| 42    | 10                              | Both L1 blocks prove 10. After restart the first read lacks the record and the app must wait for the next read.                               |
| 43–44 | 8 or 10                         | Restart at 7 after L1 advances or at 10 after a missing record. The new worker reads 10 at 101.                                               |
| 45–47 | 8, 8 or 10                      | With an initial timer poll at 6, restart at 8 during a delay, at 9 after finality advances, or at 10 after a match.                           |
| 48–49 | 10                              | Reopen at 6, then at 7 or 6. Only the reopen at 7 withdraws the file.                                                                         |
| 50–51 | 8                               | Reopen at 8. When L1 advances, restart again at 8 during a retry delay or at 9 after a commit.                                                |
| 52–53 | 10                              | Restart twice at 10. Between restarts read a target without its record or make no poll.                                                       |
| 54–55 | 8                               | The first poll overlaps finality at head 6 or 8. At 8 the app can match 8 before its next poll sees 10.                                       |
| 56    | 8                               | At head 10 the poll still needs the record at 8. Its next poll matches 10 at block 101.                                                       |
| 57    | 10                              | Both blocks prove 10. The next poll proves the Inbox at 101 and keeps the record from 100.                                                    |
| 58–59 | 8                               | The first record read fails. Finality advances during the retry. Continue through a commit or reopen before polling at 101.                   |
| 60    | 10                              | Both reads at 100 lack a record. The poll at 101 must fetch one even though the target height is unchanged.                                   |
| 61    | 8                               | Reopen at 8. The new worker's first poll sees 8 and the next sees 10.                                                                         |
| 62    | 8                               | Restart at 6. At head 10 two failed reads preserve the match at 8. The first successful retry matches 10.                                     |
| 63    | 8                               | Restart before the first poll. After two delays the worker observes 10 without the record and waits for it.                                   |
| 64    | 8                               | Reopen at 6, 6, 7 and 8. The file disappears on the third reopen. Only the fourth reopen reads 101.                                           |
| 65    | 8                               | Reopen three times at 10 without polling between launches. Read 8, then 10.                                                                   |
| 66    | 8                               | Reopen at 8. After the second failed read at 10, restart again. The new worker reads 101 immediately.                                         |
| 67    | 10                              | Poll between execution and commit at every height from 7 to 10.                                                                               |
| 68    | 8                               | Poll while 8 is pending, then commit and poll again to match 8.                                                                               |
| 69    | 8                               | From a match at 8, learn of 10 while 10 is pending. Wait for a poll after Commit.                                                             |
| 70    | 8                               | Learn of 10 while 8 is pending. Committing 8 cannot match 10.                                                                                 |
| 71    | 10                              | While 10 is pending, confirm the same checkpoint at a later L1 block.                                                                         |
| 72    | 8                               | The poll for 10 lacks the record. Commit leaves it missing.                                                                                   |
| 73    | 10                              | The record arrives before Commit. Matching still needs another poll.                                                                          |
| 74    | 10                              | Finish both requests for 10 before the first poll.                                                                                            |
| 75    | 8                               | Keep 10 pending while the worker waits to retry a failed read.                                                                                |
| 76    | 8                               | The first poll spans finality. The second sees 101 before Commit. A third matches 10 after Commit.                                            |
| 77/81 | 10                              | Reopen before or after committing 7. Only the reopen at 6 offers the root again.                                                              |
| 78/82 | 8                               | Poll for 8 after execution. Reopen at 7 or 8, then finish replay.                                                                             |
| 79/83 | 8                               | Finality advances before the reopen at 8 or 9. The next poll needs 10.                                                                        |
| 80/84 | 8                               | Poll for 10 after execution. Reopen at 9 or 10 with no match.                                                                                 |
| 85    | 8                               | Lose the finalized read while behind 8 and again after seeing 10 without its record. Retry immediately both times.                            |
| 86    | 8                               | Reopen during a delay at 8. Fail the worker's first poll, then read 10 on its next tick.                                                      |

For example, in mode 11 the observed pair `(phase, target)` goes from
`(ready, 8)` to `(catching_up, 10)` to `(ready, 10)`. The intermediate
state begins when the app sees the new checkpoint. It can outlast the
commit of 10. See [SYNC-9-6a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522)
and the [trust worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L188).

In mode 21 the target stays at 10. Its `pin` goes from 100 to 101 while
`record` stays 1. The test observes the new Inbox proof and checks that
the worker skips a second slot 257 read. In mode 22 the initial `record`
bit is 0 after the first poll, so the test requires a slot 257 read at 101. See [how the client adopts a checkpoint](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L89-L104).

The L1 block seen when opening the app (`boot.session`) and the last L1 block
observed by the worker are separate. In modes 26–35 startup finds 10
at 101 and walks back to 8 for the import. The app retains the root at
8 and starts with an empty trust target. The first poll can authenticate
8 at 100. A poll below the imported height leaves the target empty.
Once the worker has observed 101, a reply of 100 stops at the number
check before requesting an Inbox proof. Compare the [startup lookup](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L343-L368)
with the [worker's two checks](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L192-L254).
These rows describe the pinned client under scripted RPC replies.
They do not establish how often a deployed L1 source serves an older view.

**What a ready row means.** Phase 2 records `WorkerReady`, the ABCI
`/status` result. For this scenario we also read
[DATA-5.4-6](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L275)
and [SYNC-9-4/5](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L522)
as requiring the latest checkpoint authenticated during startup as a minimum
for the session. `SessionCovered` requires a match of that checkpoint or a
higher one in the same generation. `Trusted` requires both predicates.
The distinction matters when the first worker view predates the startup view.

Modes 26, 27, 31, 32 and 35 contain eight samples with `WorkerReady`
and no match covering 10 yet. In mode 27 startup reads 10, then two
polls see 8. The second poll matches 8. The status stays ready at 8
through commits 9 and 10 until a poll matches 10. The reachability
checks `NoFirstEarlierMatch` and `NoEarlierAtTip` expose this difference
at heads 8 and 10. Reaching them confirms a difference under this
interpretation. Agreement between TLC and ABCI alone cannot establish
conformance to the session rule.

The separate reachability checks can take different paths. The adapter
compares complete histories including every commit and poll.

**Clean restarts.** `ResumeJoin` saves the latest opening height in
`boot.resumeAt`. Zero marks the initial session. Each reopen toggles
`boot.oddResume`, so even consecutive launches at the same head and
pin remain observable. The finite model allows any number of clean
restarts within this one replay window. Both the committed prefix
and the original root survive. The new session starts in `acquiring` with no observed target,
cached record, match or retry delay. The [resume path](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L248-L276)
offers the root to the launcher only when the saved height still equals
the base. In mode 36 the file therefore remains available even after the
new session commits 10. In mode 37 the restart at 7 leaves the same root
in app state but no file. In both cases `Info` must return the same
height and app hash across the restart. The fixture uses `Store::new`
in a temporary directory and compares the full saved app state. It
models a clean close between commits, with the original generation and
installed stores. It does not interrupt a write or run the CometBFT
launcher during this step.

Compare the two reopens in mode 48. The app starts at 6 with a root at 8. The first reopen at 6 still offers 8 to the launcher. A commit to 7
leaves the file in place. When the next session opens at 7 the app
withdraws the file and keeps the same root on disk. Mode 49 reopens
twice at 6 and keeps the file through the commit of 10. Each direct
sample checks the genesis and publication against the opening height
of the current session.

The [JoinRefresh configuration](JoinRefresh.cfg) also checks
`CanFinishResume` at every state reached after a restart.
`ResumeDistance` counts each missing commit and one unit each for
pending finality, finishing replay, clearing a retry delay and matching
the latest observed checkpoint at 101. At zero the app has finished
replay and matched the latest checkpoint. From every positive value
some transition in `Next` must reduce the count without another restart.
This gives a finite path to completion if the required inputs arrive.

**When must replay finish?** `ResumeProgress` checks every behavior
in this configuration that meets `ResumeInputs`. At least one restart
occurs and the restart bit eventually stops changing. L1 finalizes the
last included checkpoint. The worker is eligible to poll infinitely
often, so no retry pause lasts forever. The shared `Spec` still requires
weak fairness for internal work such as committing the next block.

There is one more input assumption. If a complete poll at the current
finalized block can change state infinitely often, it must do so
infinitely often (`SF_vars(CompletePoll)`). A complete poll supplies the
record if the worker needs it. The shared comparison decides whether
the app can match it. Consider a ready app that has committed 10 but
last matched 8. Repeated read failures can alternate with timer expiry.
Weak fairness alone allows this loop because each pause disables the
complete poll. Strong fairness rules out the loop.

Under those assumptions the app eventually stays in full-node mode
with the decided tip applied and the last included checkpoint observed
and trusted. Further retry delays can still occur. TLC places no bound
on elapsed time. Safety and the decreasing-step check still cover
unbounded restarts and indefinitely missing inputs.

To follow the two L1 reads in mode 45, start at the ready match of 8.
The worker misses a poll, and L1 advances to 101 during the retry delay.
At step 11 the [start decision](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L221-L245)
reads the Inbox at 101 while the new worker still has an empty target.
The test clears the L1 call log before the first timer tick. That tick
must read the Inbox at 101 again and [request the record for 10 and
the generation start together](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L265-L275).
The app reports `catching_up` through the commit of 10. The next poll
matches the local hashes and restores `ready`.

The [Rust fixture](alignment/ancestry.rs) sets `U = 10` and commits all
ten blocks before creating the two landings. It compares each
`FinalizeBlock` response with the producer's, checks saved state after
`Commit` and queries ABCI `/status` at every step. It checks L1 calls,
the target's block identities and the reason for waiting. For every
ready result it reads the app store at the target height and compares
the EL and CometBFT hashes, including when the head is higher. A paused
Tokio clock tests the [client retry interval](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L27-L29)
one millisecond before expiry and at expiry. In modes 18, 19 and 24 the
clock advances one second before each intervening commit or change
in finality. The deadline still runs from the failed poll.
TLC checks the order of those events. ABCI commits and polls are serialized.
The trace comparison uses only the replies scripted for that history.

**When L1 advances during a poll.** In modes 54–61 and 76 the app selects the
current finalized block, 100. The fixture pauses the proof response,
checks which reads have completed and advances finality to 101. The
app must finish the outstanding read at 100. Its next poll authenticates 101. Modes 58–60 pause a retry of the landing record. The other six
pause the Inbox proof. The test also checks the L1 block of the request
that returns an error.

The trace keeps the selected checkpoint in `sampled` while `FinalizeLanding`
moves `c.final`. The next model step runs `PollAt(sampled)` and emits one
row for the completed poll. Both steps satisfy `Next`. The trace permits no
intervening commit or restart. The fixture uses a paused Tokio clock
and a 40 ms delay to check this ordering. The model makes no assumption
about the duration of an RPC.

**Between execution and commit.** Mode 69 starts this interval with
a committed head of 9 and a match at 8. Observe the same ten columns
as in the other modes. The table shows the fields that explain the
change in readiness.

| Request or event       | Committed head | Worker target | Phase       |
| ---------------------- | -------------: | ------------: | ----------- |
| FinalizeBlock for 10   |              9 |             8 | ready       |
| L1 finalizes block 101 |              9 |             8 | ready       |
| Poll at 101            |              9 |            10 | catching_up |
| Commit                 |             10 |            10 | catching_up |
| Poll at 101 again      |             10 |            10 | ready       |

The [app stages the result](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L103-L106)
before [Commit saves it](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L345-L355).
The [trust check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L149-L187)
reads committed history. Step 14 requires an enabled replay action and
stutters on the shared protocol state. Only the trace remembers the
prepared height. Step 15 takes that replay action through `Next`.
The [Rust checks](alignment/ancestry.rs) compare the pending state and EL
block with the response, check that `Info`, the app and disk still agree
on the parent, and require the same pending state to become durable at
Commit. The EL already holds 8 at import, so executing 7 preserves that
suffix. Modes 67–76 assume both requests succeed.

For modes 8, 17, 20, 27, 34, 36, 43, 45–51, 54, 61, 62, 64, 66–72, 75
and 81–86 the [worker fixture](alignment/ancestry_worker.rs) opens a
fresh app and compares all 360 scheduled status responses with the direct
replays. It checks the saved head, trust root and startup files at each
sample. It queues a status query before the first timer tick. In modes
54 and 61 it also queues `Info` during the delayed proof. The reply must
wait for the refresh to finish. In modes 67–72 and 75 the worker
also handles `Info` at each sample. The other modes send `Info` after
the first refresh. The fixture then advances a paused clock for the
[ABCI worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/server.rs#L253-L312)
to refresh trust. It sends commits and queries through the in-process
request queue. At step 11 it closes the queue, waits for worker exit,
then starts a new worker at the same head. The first tick must ask L1
for its finalized height, even during the previous worker's retry interval.
The first successful poll needs fresh proofs for the anchor and the record.

Modes 17 and 86 let `App::open` succeed, then fail the worker's first
finalized read after startup or a restart. Mode 85 fails while catching
up, once with a cached record and once without a record for the new
target. In each case the direct app
can retry without advancing time. The worker retries on its next
one-second tick. In mode 72 the record is unavailable while block 10 is
pending. Committing 10 cannot fill the missing record. The worker
must request it on the next tick. The fixture checks the exact proof
requests, including the slots and L1 block, against the previous status.
Mode 20 needs a new anchor at 101 but can reuse the same record for 10.

In modes 62, 66 and 75 the trace omits the idle time between requests.
The worker checks each of the first 29 one-second ticks after a failed
read. At every tick it must skip L1 and preserve both status and saved
state. Tick 30 must query L1. Mode 62 waits out two delays. Mode 66
waits out one and reopens during the next. Mode 75 waits out one
while 10 is pending. This adds 116 status checks
outside the trace rows. Mode 63 tests both deadlines directly, one
millisecond before expiry and again at expiry. The tests exclude public
service and signing.

This comparison uses mock L1 and EL sources. The [test block IDs](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/tests/proposal.rs#L61-L76)
come from the height and transactions. The full-node runs below cover
CometBFT, the launcher and the network independently.

#### Checking each observable join transition

```sh
python3 alignment/join_edges.py "$TLA2TOOLS_JAR" --traces
```

The [graph check](alignment/join_edges.py) exercises one bounded part of
[JoinRefresh](JoinRefresh.cfg) beyond the fixed schedules. The four
starting inputs combine the landing at L1 block 100 (8 or 10) with
the L1 block at startup (100 or 101). Block 101 always shows 10.
Each prefix starts a fresh ABCI app at 6 with mock L1 and EL sources.

Each row reads `step base initial session final head floor root phase target record pin published paused`.
The first five columns describe the input, including the L1 block at the
latest open (`session`) and the current finalized block (`final`).
The next eight columns use the same observations as `AncestorTrace`.
The driver tracks the retry gate in `paused`. Step 8 checks that a
refresh one millisecond before the deadline skips L1, then advances to
the deadline. Reaching it does not trigger a poll by itself.

The ABCI driver explores inputs from client results before running TLC.
It expands each distinct row without the step number once. Separately,
[JoinEdgeTrace](alignment/JoinEdgeTrace.tla) selects steps of `Next`
and exports their sources, labels and results. Store installation and
supervisor activation leave those observations unchanged. The runner
compares both sets and drives the app again with a shortest input path
to each model edge. Opposite tie orders exercise different paths to the
same state. Both searches retain actions that leave the row unchanged.

TLC then follows the observed sequences from `Init`. Every
prefix has a separate position in a tree, including paths that return
to the same observation. This rules out accepting a path by splicing
edges from incompatible internal states. For each noninitial prefix,
a control substitutes an actual outcome of the same action and starting
inputs from a different prior state. TLC must reject that extension.

There are 308 distinct projected states and 1,359 labelled edges,
including four starts. The other edges cover 212 commits, 280 complete
polls, 177 missing records, 70 finality advances, 280 failures to read
finality, 28 retry deadlines and 308 clean reopens.
The 280 failures start in three phases. The 72 acquiring and 180
catching-up states permit an immediate retry. The 28 ready states
require a pause.

The two traversals yield 2,288 distinct prefixes. The runner adds 1,028
prefixes to exercise the next read after each failure, deadline or
reopen. These include 27 intermediate deadline checks and 1,001 complete
polls. A paused endpoint must wait until expiry even when commits or a
finality advance intervene. Each follow-up poll requires a real request
for the finalized height from the mock L1. The combined check covers
3,316 distinct prefixes and 3,312 controls.

The input set uses the current finalized view, only withholds records
when the client needs a read and keeps each commit and poll atomic.
The fixed schedules separately cover older replies,
requests in flight and interrupted commits. The graph does not bound
hidden client state or establish equivalence for every possible history.

**Consecutive actions.** Add `--pairs` to the graph command to test the
next input after every labelled edge. A pair identifies the starting
observation and both actions in order. The runner first rejects any
projection in which a source and input have multiple results.

For example, a failed finalized read can leave an acquiring app at the
same observable state. Reading again from a fresh app would miss the
effect of the failed call. The pair check delivers the second input
after that specific failure. It also covers consecutive reopens at a
fixed head and the first read after a deadline.

The default searches and retry probes exercise 2,700 of the 6,144
pairs, including pairs that start with the initial observation. The two
searches choose different histories for 929 edges. The pair check tries
every permitted next input on **both** histories and reuses a replay
only when all inputs and observations match.

This adds 6,955 client runs. TLC rechecks the combined 10,271 distinct
prefixes and rejects 10,267 substituted outcomes. It splits the trees
by starting input and checks up to 4,096 samples at a time, replaying
each path from initialization. The check covers those two searches'
representative paths. It cannot rule out an effect that requires a
longer history.

#### Replay through the CometBFT handshake

The last two rows of the table exercise the same 79 `AncestorTrace`
schedules. Both cover 46 reopens across 34 schedules at heights 6
through 10. The [Rust fixture](alignment/ancestry_socket.rs) supplies
the block inputs. The [Go peer](alignment/testdata/ancestor_test.go) builds and
signs blocks 6–10 and returns the Comet block IDs over loopback TCP.
The Rust fixture uses those IDs in the two mock L1 landings before
opening the ABCI app. The parent Comet ID at 5 is symbolic.

Follow mode 64 to see which component owns the next transition.

1. The app imports height 6 with a trust root at 8. Before the first
   reopen, the launcher installs both databases. `node.NewNode`
   consumes the offline marker at 6. The driver saves block 7 and its
   seen commit without applying it.
2. Reopen twice at 6. Both times the app offers the same root. The
   launcher must keep the existing block store. The state and app are
   still at 6 while the driver checks the pending block and commit at 7.
3. At step 2 the stock handshake applies 7. The file remains until the
   next reopen at 7, which withdraws it. The regular block executor
   applies 8. After finality advances, reopen at 8 and follow the
   newer landing through commits 9 and 10.

Each row compares ABCI `Info`, `/status`, the peer hashes, the saved
app root and the published files. After installation it also checks
Comet state, block store height, the seen commit and the offline marker.
The first published file supplies the two root columns. Rust checks
them against the durable state even after the file disappears.

Mode 42 distinguishes a change in L1 block from a change in checkpoint.
Blocks 100 and 101 both prove height 10. A control substitutes 8 only
for the observations at 100. The final match is unchanged, so rejecting
this trace requires checking the intermediate rows.

**During a normal commit.** Modes 67–76 pause the CometBFT block
executor at the call to `Commit` on 13 blocks. The Go peer checks that
the block, its seen commit and the `FinalizeBlock` response are already
saved while Comet state still describes the parent. It queries the app
over the same socket before forwarding the original call exactly once.
Mode 67 uses the block executor for all four blocks, including the
first saved block. Mode 69 repeats the five observations in the table
above. Mode 76 changes L1 finality while a proof read is in progress
inside this interval.

**Which side of Commit?** Modes 77–80 stop just before the app processes
`Commit` at heights 7–10. Modes 81–84 stop just after the app saves
the same blocks. In each pair CometBFT has stored the block and the
`FinalizeBlock` response, and its state still ends at the parent.
The [stock handshake](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L425-L450)
chooses how to resume from the height returned by `Info`.

| At block 10                             | Before app Commit (80)                        | After app Commit (84)                                        |
| --------------------------------------- | --------------------------------------------- | ------------------------------------------------------------ |
| EL head, Comet block store, Comet state | 10, 10, 9                                     | 10, 10, 9                                                    |
| App head at reopen                      | 9                                             | 10                                                           |
| Poll for 10 just before the reopen      | catching_up                                   | ready                                                        |
| Worker immediately after the reopen     | acquiring                                     | acquiring                                                    |
| Handshake                               | Send the decision at 10 again, then commit it | Use the saved response without calling the app to execute 10 |
| First poll after the handshake          | ready                                         | ready                                                        |

In mode 80, step 11 clears the prepared
height. The next step 2 commits the saved decision. In mode 84,
step 2 has already advanced the shared model. Catching up Comet state
requires no further app transition. The socket fixture checks the
sequence of actual `FinalizeBlock`, `Commit` and reopen events. It also
compares the original and replayed request, response and app state.
The Go peer reads the saved response before and after the handshake.
The direct Rust run checks every payload sent to the mock EL after
reopening. These interruptions happen between completed writes. The
model does not represent a partially written database.

These runs use the launcher functions, stock handshake and block executor
with an on-disk ABCI store. Echo messages schedule the app reopens and
polls. The socket stays open. The fixture advances the Tokio clock
only inside these messages. Step 7 probes one millisecond before the
deadline. Step 8 can arrive later than the deadline if transport takes
longer than a millisecond. The direct run also checks the exact boundary.
The Go process keeps a 30-second wall timeout per schedule. Neither run
measures production latency or exercises P2P, launcher supervision or
validator signing by the joining node.

### Join and restart a non-voting full node

Use the [live recovery prerequisites](#recovery-with-a-live-launcher-and-three-peers).
Each run needs six local Docker networks for Anvil, four validator
ELs and the joining node's EL. The full node runs the pinned
[app and launcher](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/bin/client/tests/support/recovery/full_node.rs#L23-L91)
with no validator key directory.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario FullNodeResume --traces
python3 alignment/join.py "$TLA2TOOLS_JAR" --traces
```

Start with the row for target 12. The EL has imported 10. The Inbox
parent path is 12 → 11 → 10. The node can authenticate 10, prepare
the state at 8 and replay 9 through 12. Its trust target is 12 even
though the bootstrap file names 10. Compare the import at 8. The
path 10 → 7 skips 8, so the app waits for the EL to reach 10 before
publishing a start.

| Imported EL | Parent of initial target | Initial target | Wait for | Bootstrap height | First local Comet block |
| ----------: | -----------------------: | -------------: | :------: | ---------------: | ----------------------: |
|     0, 1, 2 |                        0 | same as import |   none   |             none |                       1 |
|           3 |                        0 |              3 |   none   |                3 |                       2 |
|           2 |                        2 |             10 |    EL    |               10 |                       9 |
|           8 |                        7 |             10 |    EL    |               10 |                       9 |
|          10 |                        9 |             10 |   none   |               10 |                       9 |
|          10 |                       11 |             12 |   none   |               10 |                       9 |
|          10 |                        0 |              9 |    L1    |               10 |                       9 |

[JoinTrace](alignment/JoinTrace.tla) uses the same Etna model twice.
StateSync covers startup. FullNodeResume covers the next session.
The [driver](alignment/join.py) sends only the first three columns to
a fresh network per history. Nine independent networks use the
[Rust schedules](alignment/join.rs). Each direction compares 39 startup
observations and 36 after restart. Reverse replay also checks 644
altered histories, including a missing session, an out-of-order
replay and a stale publication.

Each trace row begins with the three inputs, followed by
`event floor root height earliest published`. Floor is the imported
app base, root is its retained Comet trust height and published is the
trust height offered in `bootstrap.json`. All three are zero for a
start from genesis. Follow the [observations](alignment/join_full.rs)
in order. The final row of the table uses events 8 and 9 in place of
event 1. The first three columns still identify the initial inputs.

- **8.** The app reports that its EL at 10 is ahead of finalized
  checkpoint 9. Switch the local Anvil to mining only on transactions.
- **9.** Include 10. Hold the latest and finalized L1 blocks fixed.
  Check both canonical Inbox views, the unchanged EL and two more
  waits so at least one new poll began after inclusion. Check that
  neither wait installed state or published a start. Then mine until
  that same L1 block has finalized and resume interval mining.
  Continue at event 2 with a target of 10.

1. On the two EL backfill paths, the app requests EL sync. Before
   connecting the EL to a peer, check that no app state, genesis,
   bootstrap file or Comet log exists.
2. Compare the entire published genesis with the validators' document
   and check its app hash against EL block zero. For a landed start
   verify both bootstrap hashes. Height is the base at this step.
3. Check each [Commit log entry](alignment/join_commits.rs) through
   the target against the EL. The [app logs after saving state](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L342-L355).
   Require the next entry too, even for an empty prefix.
4. Read the ready target and earliest local block from the running
   node. Load the app state at that exact status height and compare its
   generation, chain ID and trust root with the expected session.
   Check zero voting power, the validator set at a common round,
   Comet block IDs, EL headers and the parent hash carried in
   each Comet header. Check the reported L1 block against the current
   finalized height and canonical header. Read the checkpoint, landing
   and generation at that block in both sessions.

5. Stop the full node at a durable height `b` at least two blocks above
   the target. Land through `b + 2` while it is offline. Restart the EL,
   app and CometBFT with the same stores. Check the saved root and
   genesis. The app must [withdraw the bootstrap file](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/start.rs#L247-L278).
6. Compare the commits at `b + 1` and `b + 2` in order.
7. Authenticate the new target and check the same earliest local block.
   In events 5–7 only the height column is relative to `b`. The four
   rows have heights 0, 1, 2 and 2.

FullNodeResume calls the saved height 41. Peers have decided 42 and 43. The node can replay both before the worker matches the new
checkpoint. Compare `NoResumeAwaitRecord` with `NoResumeLatest`.
The [worker can cache the record before catching up](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L150-L169).
The model combines reading and matching. An older match becomes
insufficient when the worker learns about 43 (`NoResumeRefresh`).
Fair internal work covers replay. A missing external record can
delay trust indefinitely.

The model keeps the full node outside signing throughout this second
window. The Rust test separately checks zero voting power. The shared
committee weights do not model the full node's membership or establish
progress at 44.

The [lander fixture](alignment/join_landing.rs) submits exact batches
to a local Inbox with a mock proof. It checks the receipt, parent link,
both hashes and two peers. For the skipped import the model also has
an old record outside the active path. The live run only skips 8.
The four peers keep producing blocks. The first comparison ends at
the matched target. The second holds the original root and base fixed
and schedules the new landing before replay. It distinguishes a
previous checkpoint below the stop from one at the stop (40 or 41).
Both give the same projected rows. The client sometimes needs an
intermediate landing at `b` to release backpressure.

The comparison omits the variable-length interval between sessions,
absolute anchor ages and the timing of trust refresh relative to
individual commits. The ready observations can follow further commits.
This run needs successors and cannot establish progress at a halted tip.

#### What happens when two more checkpoints land during a restart?

```sh
python3 alignment/resume_chain.py "$TLA2TOOLS_JAR" --traces
```

[ResumeChainTrace](alignment/ResumeChainTrace.tla) uses the same
`FullNodeResume` actions. Join at `s = 3` or `4`, then stop at
`H = s + 4`. The next finalized checkpoint is respectively `H−1` or
`H`. A second landing reaches `H+2`. Finalize it either before restart
or after replay and a match on the intermediate checkpoint. In the latter
case, compare events 6 and 8. In that schedule, `ResumeOrder` requires
the intermediate match before the test releases finality. The model
also checks that all sampled holds retain the original trust root.
The test controls L1 finality to exercise this order. Other nodes do
not need to wait for that match.

[The full node](alignment/resume_chain.rs) restarts its EL, app and launcher.
At each height limit it checks every retained ABCI state and every Comet
block against the EL and a peer. The ABCI floor follows the adopted
checkpoint. Comet keeps blocks from `s−1` onward. The saved trust root
remains available after the temporary startup offer disappears.

TLC drives two cases. Rust covers all four. The model projects the first
two replayed heights and the observations at the limits. Rust checks the
longer history. The test does not enable Comet pruning.

### How does a join proceed when one peer has pruned blocks?

```sh
python3 alignment/pruned_peer.py "$TLA2TOOLS_JAR" --traces
python3 alignment/pruned_join.py "$TLA2TOOLS_JAR" --traces
```

Both runs use the launcher's pinned CometBFT v0.40.1. The app at
this revision returns a zero retention height. Each test explicitly
prunes a stopped store with `PruneBlocks` and reopens it. Neither test
enables automatic pruning on a running validator.

1. [PrunedPeerTrace](alignment/PrunedPeerTrace.tla) isolates the
   [block store and block pool](alignment/testdata/pruned_peer_test.go).
   The peer keeps bodies from K through 6. Within the evidence
   window, the canonical commit and header metadata survive below K
   even though the body and seen commit disappear. With only that peer
   and a request starting at 1, the pool reports a maximum of zero and
   `IsCaughtUp()` can already be true. The joining store is still empty.
   This flag alone says nothing about an Etna trust match.
2. A second source offers blocks through K−1 or K. With the shorter
   prefix the pool can apply only through K−2. Block K−1 needs a
   successor before it can be verified. Extend the offer through K,
   deliver requested blocks in reverse order within each range and
   repeat the overlapping reply. Check both slots before each apply,
   verify commits through 5 using block 6, then reopen the local store.
   TLC drives K = 3 and 4 with the archive responding first at K.
   Go independently tests both offers for each K from 2 through 6 with
   the pruned peer responding first. Verify each retained signed header
   below K against the unchanged validator set. This component test
   uses a single signer and a base ABCI app with controlled delivery.
   It does not validate an evidence accusation or run the P2P reactor.
3. [PrunedJoinTrace](alignment/PrunedJoinTrace.tla) follows a non-voting
   Etna node against four real peers. Hold them at `s+4`, stop peer 3
   and prune a copy of its block store to `s+1` or `s+2`. Restart that
   peer and compare RPC availability at every replayed height. The
   other three peers retain the missing prefix. [The join](alignment/pruned_join.rs)
   checks the EL, Comet blocks, local retention and trust at `s`.
   The first two blocks use the shared `HaltedJoin` actions. The projection
   samples the next four separately. The availability mask cannot
   identify which peer supplied each block.

The live run uses the full-node prerequisites above. For the checkpoint
and peer base, TLC selects (3, 4) and (4, 6). Rust selects (3, 5) and
(4, 5). Peer selection with all sources missing a body and pruning
concurrent with a join remain outside this comparison.

### What if every remaining peer lacks a requested block?

```sh
python3 alignment/peer_gap.py "$TLA2TOOLS_JAR" --traces
```

[PeerGapTrace](alignment/PeerGapTrace.tla) follows the stock CometBFT
block pool for a signed chain through height 6. The local store starts
at H−1, with H either 3 or 4. A suffix peer has retained metadata for
H but pruned the body. Disconnect the only supplier before (`cut = 0`)
or after (`cut = 1`) its reply. At events 3 and 4 no remaining peer
has H. Even a received reply must leave the pending slots when the
requester resets.

The [Go test](alignment/testdata/peer_gap_test.go) extends the lagging
peer (`route = 1`) or adds an archive peer (`route = 2`). `eligible`
encodes sources for H. Mask values 1, 2, 4 and 8 identify the
departing peer, lagging peer, suffix and archive respectively. Events 1
and 2 record requests and replies. Both suppliers answer for H+1 in
opposite orders across the two cuts. The test groups actual requests by
height, so it makes no claim about channel order between heights.

Follow events 5, 6 and 7 from successor verification to block save and
application. At event 8 the reopened stores agree at 5. Block 6 served
as a successor. TLC supplies four schedules and Go runs all eight,
including the four shared schedules. The test holds the pool open even
when `IsCaughtUp` returns true. The flag describes a pool heuristic.
A full reactor handoff, Etna trust and end-to-end join progress require
separate evidence.

### Join and restart without a successor

Run the same [full-node driver](alignment/join.py) with the peers held
at their last committed block. Use the same prerequisites as above.

```sh
python3 check.py "$TLA2TOOLS_JAR" --scenario HaltedJoin --traces
python3 alignment/join.py "$TLA2TOOLS_JAR" --halted --traces
```

| Imported EL | Parent | Tip | Bootstrap height | First Comet block | Events through first readiness | Restart |
| ----------: | -----: | --: | ---------------: | ----------------: | ------------------------------ | ------- |
|           1 |      0 |   1 |             none |                 1 | 2, 3, 4                        | 5, 7    |
|           2 |      0 |   2 |             none |                 1 | 2, 3, 3, 4                     | 5, 7    |
|           3 |      0 |   3 |                3 |                 2 | 2, 3, 3, 4                     | 5, 7    |
|          10 |      9 |  10 |               10 |                 9 | 2, 3, 3, 4                     | 5, 7    |
|           0 |      0 |  10 |               10 |                 9 | 1, 2, 3, 3, 4                  | 5, 7    |
|           2 |      2 |  10 |               10 |                 9 | 1, 2, 3, 3, 4                  | 5, 7    |
|           8 |      7 |  10 |               10 |                 9 | 1, 2, 3, 3, 4                  | 5, 7    |
|           8 |      8 |  10 |                8 |                 7 | 2, 3, 3, 3, 3, 4               | 5, 7    |

Compare the last two rows. With parent 7 the app waits for the EL to
reach 10. With parent 8 the app uses the imported checkpoint at 8,
starts from base 6 and replays 7–10. In both cases only 10 can satisfy
the latest target. The node must keep its original Comet base on
restart. The full-node driver first samples readiness at or after 10.
`NoTipAncestor` and `NoTipPenultimate` reach heights 8 and 9.
`NoTipBeforeMatch` reaches 10 before the comparison. `NoTipRetained`
shows a later match at 10 after reopening. The [ABCI comparison](#trust-between-commits)
observes the intermediate heights in the first session. The model also keeps
a disconnected record at 8 in the skipped case. The live fixture
creates just the parent path.

The import at 2 illustrates a separate cutoff. With tip 2 it starts
from genesis and reopens without a bootstrap root (`NoTipGenesis`).
With tip 10 and parent 2 it needs EL backfill even though the parent
is on the active path (`NoTipShallow`).

`boot.oldest` records the first Comet block saved. On a genesis start
it first changes from zero when block 1 commits. With a landed start it
changes when Comet saves the first block above the offline base, before
the app commits it. A seen commit alone leaves the block store empty.
Both ready observations use this saved height for `earliest`. The moving
origin case above starts before there are any blocks. Its live sample
uses the first successor at 1, outside the initial model window.

The [fixture](alignment/join_full.rs) sets the unsettled limit to
the intended tip. All four validators must store that block before
any landing. Two validators then go offline. The two remaining peers
serve history but lack a quorum to decide a successor. The lander
can now advance the Inbox to the tip. The full node has no validator
key. This setup tests access to committed history during a halt. It
makes no claim about consensus progress with half the voters offline.

The tip is 41 in [the model](StateSync.tla). Follow the empty EL through
`NoTipBackfill` and the two commits through `NoTipFirst` and
`NoTipFresh`. Stop the ready node, advance only L1 and restart with the
same stores. `ReopenTip` clears the session match and withdraws the
bootstrap file. Any saved root remains pinned to 100 in the model. The new session
sees the same checkpoint at 101. Separate witnesses `NoTipUnmatched`,
`NoTipMissingRecord` and `NoTipRechecked` can start from different imports.
A missing read can still delay
readiness. [JoinTrace](alignment/JoinTrace.tla) uses the original node
throughout this run.

At both ready observations, compare the full node with both peers at
the exact tip, including the block IDs, EL heads, validator lists and
saved app state. Only a node that used a landed start keeps a bootstrap root.
The [commit log](alignment/join_commits.rs) must end at the tip on
the first start and contain no commits on restart. Events 5 and 7 both
report zero progress. The second ready target must reference a
canonical finalized L1 block mined after the stop. That check uses
the real L1 numbers outside the nine projected columns. A status
sample can already be ready when taken. The [socket comparison](#trust-before-the-first-poll)
observes the intermediate phases under controlled RPC availability.

Each direction checks eight histories and 52 observations on fresh
networks. The reverse comparison rejects 458 altered histories,
including exchanging the parents of the last two rows, matching just
the imported ancestor, committing at restart and republishing the saved root.

## When do new rules and a planned stop take effect?

[Section 10.1](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L596-L609)
uses two clocks. A ruleset applies according to the **candidate's timestamp**.
A planned stop checks the **parent's timestamp**. With activation time
`T = 1760008004`, the first anchor at L1 height 666 has time `T - 12`.
The fixture then advances L2 time by two seconds per block.

| Schedule                                   | Block 7 at T | Block 8 at T + 2    | Last commit in the example |
| ------------------------------------------ | ------------ | ------------------- | -------------------------: |
| Unsupported ruleset at T                   | Wait         | No request          |                          6 |
| Stop at T                                  | Commit       | Stop                |                          7 |
| Stop at T and unsupported ruleset at T + 2 | Commit       | Stop takes priority |                          7 |
| Stop moved to T + 2                        | Commit       | Commit              |                          8 |
| Schedule cancelled in time                 | Commit       | Commit              |      9, the end of the run |

Run the [comparison](alignment/upgrade.py) after the Forge and Rust setup above.

```sh
python3 alignment/upgrade.py "$TLA2TOOLS_JAR" --traces
```

1. [UpgradeTrace](alignment/UpgradeTrace.tla) supplies two owner calls for each
   of ten cases. [Forge](alignment/UpgradeTrace.t.sol) also runs the same grid
   from its own inputs against the [Inbox proxy](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L314-L354).
   With a minimum lead of 7,200 seconds an initial stop exactly that far
   ahead is accepted. A later attempt to change the schedule at the lock
   boundary is refused. Cancellation uses the maximum uint48 for the rules
   time (represented by 10,000 in the trace) and zero for the stop time.
2. The runner checks all four fields against the raw word in slot 260.
   [The ABCI fixture](alignment/upgrade.rs) installs that final word in a
   mocked L1 block. The first L2 block anchors it. Later blocks inherit it.
   The first consensus time comes from the generation record. Subsequent
   BFT times are controlled inputs two seconds after each parent.
   For each pair of writes, run once without interruption and once with a
   fresh application on the committed store after height 6 (step 90).
   These are 20 histories sharing the same ten pairs of calls.
3. Check [the app's rule choice](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/rules/upgrade.rs),
   proposal preparation, peer validation, committed height and persistent
   halt evidence. When the app declines to propose, the fixture constructs
   a peer proposal. It clears the preparation status first so that a stale
   label cannot explain the peer rejection. After rejection it also injects a hypothetical
   `FinalizeBlock` without a cached verdict. A planned stop then records a
   fatal halt. An unsupported ruleset leaves the call pending for the
   observed 15 seconds of virtual time. Neither path advances the store.

The injected call makes no claim that peers decided a rejected proposal.
The fixture uses a mocked execution engine and keeps the L1 anchor fixed.
It does not run the governance timelock, replace a binary or show progress
after operators install software for the new ruleset.

### Does changing the client binary release a scheduled pause?

```sh
python3 alignment/rollout.py "$TLA2TOOLS_JAR" --traces
```

[RolloutTrace](alignment/RolloutTrace.tla) covers an operational restart
under START-10.1-2. It shares the [schedule writes and timestamp
comparisons](alignment/UpgradeSchedule.tla) with UpgradeTrace. It retains
which side of the threshold the parent and candidate occupy. The
[preceding comparison](#when-do-new-rules-and-a-planned-stop-take-effect) checks the exact seconds around the threshold.

The [runner](alignment/rollout.py) also needs commit
`b91809d780f555db9583b92214318115aff7b745` and its locked Cargo dependencies
in the local cache. It builds the earlier binary separately and checks
that the two commits have identical SPEC, contracts, ABCI and Etna core
sources and Comet launcher tree. The current Reth and launcher stay fixed.

The [one-validator network](alignment/rollout.rs) starts with a pending
ruleset or stop on the deployed Inbox. The earlier CLI commits in
that signing domain. Stop it, optionally cancel the schedule and move
finalized L1 time past the original threshold. Switch to the current
binary either before or after the earlier build tries to make progress
past that threshold. Four model inputs and four different Rust inputs cover the
eight combinations.

| Remaining schedule | Observed result                                                                                                                                |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| Ruleset 1          | Both builds support only 0. The app reports `unsupported_ruleset` before committing the first candidate. The committed anchor stays unchanged. |
| Planned stop       | Commit the boundary block, then pause on its child. A restart cannot extend the chain.                                                         |
| Cancelled          | Adopt the new anchor, commit and confirm with a successor.                                                                                     |

`advance` counts live progress from the previous stopped head, capped at
two. Check any additional commits during shutdown separately against the
app and EL. The next start checks the retained Comet ID. A pause is a
live status with no fatal evidence. These two builds do not test a schema
migration, execution under ruleset 1 or a mixed-version quorum.

## Proposer selection after offline bootstrap

[Issue #22547](https://github.com/taikoxyz/taiko-mono/issues/22547) tracks
the stable v0.40.x release and fresh stores for all participants, including
RPC providers. This comparison isolates the server-side priority change
in [CometBFT #6227](https://github.com/cometbft/cometbft/pull/6227).
The tracker also covers first-block crash recovery and two block sync
changes. This test cannot qualify a release or a migration.

With Go 1.25 or newer and Python 3, run

```sh
python3 comet/check.py
python3 alignment/proposer.py "$TLA2TOOLS_JAR" --traces
python3 check.py "$TLA2TOOLS_JAR" --scenario ProposerRestore --traces
```

[The runner](comet/check.py) checks the v0.40.1 module checksum, runs the
stock control, applies only the `LoadValidators` change in a temporary copy
and checks the source digest before and after the change. Each run uses
fresh stores. The two loopback RPC servers share one full replay history.
[The fixture](comet/testdata/restore_test.go) starts at 127, activates four equal
validators at 129 and replaces one at 130. The resulting weights are
`[10, 10, 10, 3] × 10^15`. For each checkpoint it calls
`node.BootstrapState` at `s − 2` with the trusted Comet hash at `s` and
the app hash at `s − 2`,
reopens the stores and applies the same blocks through 141.

| RPC source         | Checkpoint  | Both priority vectors match replay | Round-zero proposers from s + 1 through 142 | Prevote at 141 | Prevote at 142 |
| ------------------ | ----------- | ---------------------------------- | ------------------------------------------- | -------------- | -------------- |
| v0.40.1            | 130         | Yes                                | All match                                   | Block          | Block          |
| v0.40.1            | 136         | No                                 | First difference at 142                     | Block          | Nil            |
| v0.40.1 with #6227 | 130 and 136 | Yes                                | All match                                   | Block          | Block          |

The [stock RPC store](https://github.com/cometbft/cometbft/blob/22a34944f1b94d090d8a485433716cea8029a596/state/store.go#L557-L570)
advances priorities in bulk. The fix advances once per height, as live
execution does. The test compares the priorities of `Validators` and
`NextValidators` at bootstrap and after every application. The light
client can infer different cached proposers for the already decided
heights `s − 1` and `s`. The first locally advanced proposer matters
at `s + 1`. Agreement at one later height can still hide a difference.

[The vote test](comet/testdata/prevote_test.go) delivers a proposal signed by the
replay proposer to both consensus states. It checks the signed round-zero
prevote and a separate signer refusal. After rejecting the author the
joining node prevotes nil at timeout. Both heights are independent probes
with one voter. The fixture supplies synthetic ABCI updates and blocks
directly. It omits real staking, EL execution, the Etna launcher, P2P
block sync and the stable release binary.

The [two-way comparison](alignment/proposer.py) pairs the last probe
at `s = 136` with [model height 44](alignment/ProposerTrace.tla). It starts
from `ProposerRestore` and takes the shared `Next` steps through join and
activation. Both directions use the same two source choices. The Go
fixture runs both on its own before TLC supplies each choice separately.
Each run uses a fresh copy of the pinned dependency. Source 1 is stock
v0.40.1. Source 2 has the one change above. Only source 1 describes the
launcher's pinned dependency.

| Source | Local proposer matches replay at 142 | After offering the proposal                       | First signed prevote |
| ------ | ------------------------------------ | ------------------------------------------------- | -------------------- |
| 1      | No                                   | Rejected, still in the proposal step with no vote | Nil at timeout       |
| 2      | Yes                                  | Accepted, block parts delivered                   | Block                |

Read `source event height agrees rejected signed block nil` in the
output. Event 1 precedes delivery. Event 2 records a rejection with
no signing request and an empty vote queue. Event 3 records the vote
after exactly one signing request and signature verification. Acceptance
and block delivery have no separate observation in this projection. The
Go controls include a separate refusal using the same validator key,
the replay node, height 141 and the earlier checkpoint. The comparison
observes one voter and stops before a quorum. The model uses symbolic power 1:2 for
this projection. The Go fixture uses the four weights above. They do not
share a power calculation. The `signed` field says nothing about persistence
on disk.

[ProposerRestore](ProposerRestore.cfg) leaves priority arithmetic to Go. In
`NoAlignedVote` the corrected path commits with both voters. The remaining
cases deliberately use the pre-fix control. In `NoTrustedNil`, B's exact
two thirds fall short of a strict quorum when A prevotes nil. In
`NoMinorityNil`, B has three quarters and can commit. `NoNilWait` reaches
the interval between rejection and timeout with a newer target pending.
These are first-round outcomes with symbolic power. They establish neither
a permanent halt nor conflicting commits.

## Execution layer waits and signing power

A timeout, disconnect or SYNCING result from A's execution layer (EL)
leaves ProcessProposal pending. Once the EL accepts X, A first prevotes X
at 42/0, even if B already decided Y at 42/1. A then applies Y. The selected
schedule handles queued votes and timeouts together after the call returns,
before A joins or learns round 1. A definitive invalid result yields nil.

[Committee](Committee.tla) uses external signing powers. At 42 and 44,
A has power 1 and B has 0, 2 or 3. WalReplay scales both weights by two
at 44 and splits one unit from B into C. A quorum needs **strictly more
than two thirds**. At 43 the original generation can require both voters
(1 and 2) or let B decide alone (0 and 3 or 1 and 3). The A → B → A case follows the
[Lean handover example](https://github.com/taikoxyz/taiko-mono/blob/4cf335bedf6960d22e3fb70bf121de0ef3c5ada2/packages/formal/etna/tests/LandingSegment.lean#L200-L228).
The `RosterWait` comparisons below obtain the 1 and 2 and the 1 and 3
sets from a single full staking snapshot per run. The other fixtures
supply voting powers as inputs.

In the sole-signer fixture B receives the commit only after A learns it.
In the mixed fixtures B can learn the decision independently of A.

### Which block does the app commit after waiting?

Run the [ABCI comparison](alignment/wait.py) with the
[Rust prerequisites](#compare-anchor-checkpoint-and-backpressure-decisions-with-the-rust-app).
The relevant rules are RECOV-8-3 and RECOV-8-6a in the
[pinned spec](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L466).

```sh
python3 alignment/wait.py "$TLA2TOOLS_JAR" --traces
```

Start with mode 3 and compare routes 2 and 3. Both start at height 41
and commit Y at 42. On both routes
[ProcessProposal](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/process.rs#L26)
waits for the EL and then accepts X. Route 2 checks Y in the next round.
Route 3 first sees Y in FinalizeBlock, so the app must validate Y even
though it already cached X. Route 1 commits X and advances the L1 anchor
from 100 to 101. Y inherits 100. Both anchors refer to checkpoint 40.

| Mode | Input at the app                                          | Routes  |
| ---- | --------------------------------------------------------- | ------- |
| 1–3  | newPayload times out, disconnects or returns SYNCING      | 1, 2, 3 |
| 4    | newPayload returns INVALID for X                          | 2, 3    |
| 5    | The L1 header for X is available but still lacks finality | 2, 3    |
| 6    | The first forkchoice update loses its connection          | 1       |
| 7    | SYNCING for X, then the same forkchoice interruption      | 1       |

[WaitTrace](alignment/WaitTrace.tla) projects the shared transitions onto
`mode event route subject result disk selected anchor`. Subject and
selected encode X as 1 and Y as 2. Selected stays 0 until Commit.
Events 1 and 3 sample a pending proposal and a pending finalization.
Event 2 records each proposal response (1 accepts, 2 rejects). Event 4
records the committed block. The
[Rust test](alignment/wait.rs) holds the same future across the retry,
checks the calls to the mock EL and L1, and reads the store before and
after Commit. In modes 6 and 7 it observes the
[canonical block check](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L368)
before retrying. The model combines successful FinalizeBlock and Commit.

The runner compares all 15 input pairs and 47 observations, then checks
the independently scheduled Rust histories and 164 altered histories in
TLC. The controls include inserting an extra judgment of Y on route 3.
The fixture shifts local heights by 39 and L1 heights by 35, with an
unsettled limit of 4. It uses a paused Tokio clock, a temporary store
without fsync and synthetic Comet block IDs. This comparison covers the
app's view of the calls. It assumes the delivery route and measures no
network latency or peer quorum.

### Does the first vote stay in the waiting round?

Run [wait_vote.py](alignment/wait_vote.py) with Go and the pinned module
cache available. The runner checks the launcher's CometBFT version and
checksum, then builds the [consensus test](comet/testdata/wait_test.go) in a
temporary copy of that release.

```sh
python3 alignment/wait_vote.py "$TLA2TOOLS_JAR" --traces
```

In mode 3 the test holds the local ABCI response while a signed peer
prevote for nil and a proposal timeout arrive. The stock
[receive loop](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L789-L876)
remains inside ProcessProposal. On release, FilePV signs X at 42/0 with
both inputs still queued. Mode 4 rejects immediately and signs nil.

[WaitVoteTrace](alignment/WaitVoteTrace.tla) records
`mode power event height round vote peer timer applied saved`. Power
belongs to B. A has one unit at height 42. Vote tracks A's **first prevote**
(0 absent, 1 X, 2 nil). Peer and timer count queued inputs. Applied is
the height in Comet's state store. Saved indicates the presence of block
42 in the block store, where the test also verifies its seen commit.

| Event | When the sample is taken                                  |
| ----- | --------------------------------------------------------- |
| 1     | ProcessProposal is waiting and inputs have arrived        |
| 2     | A has signed the first prevote                            |
| 3     | A has handled the timeout and peer vote                   |
| 4     | FinalizeBlock is waiting with block 42 saved and state 41 |
| 5     | Commit has returned and consensus has entered height 43   |

The test pauses the receiver after the first prevote. In the two-voter
fixture it calls the stock timeout and message handlers in that order,
with the local vote still undelivered. B's 2 out of 3 alone produce no
new signature. B's 3 out of 4 trigger a nil precommit. The Go fixture
checks this extra signature separately. The model groups both queued
inputs into one drain.

Modes 6 and 7 run a sole signer through
[block storage and application](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1765-L1820).
The fixture supplies the round's single
[proposal timeout](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1204)
during the first blocked call. In mode 6 it arrives during FinalizeBlock
and stays queued until the test stops at the start of height 43. In mode 7
it arrives during ProcessProposal and is consumed after the prevote.
No second timeout is supplied during FinalizeBlock. The ticker is stopped
so these tests impose the arrival order and measure no elapsed time.

All five histories and 14 observations are compared in both directions,
with 116 altered histories rejected. This test uses temporary LevelDB
stores, a synthetic parent block ID, a local ABCI stub and a no-op WAL.
It omits votes and committee membership at 43, P2P gossip and restart.

### What if the queued votes arrive in another order?

The same command runs [TestEtnaDrain](comet/testdata/drain_test.go). After A
signs X (action 0), vary the order of the stale proposal timeout (1),
A's prevote for X (2) and B's nil prevote (3). Then vary the order of
the two nil precommits from A (5) and B (6). Expire only the waits that
[Comet schedules](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2362-L2410).

| B's power | When A signs a nil precommit                            | When A schedules the precommit wait |
| --------- | ------------------------------------------------------- | ----------------------------------- |
| 2 of 3    | After both prevotes and the prevote wait (4)            | After both precommits               |
| 3 of 4    | On B's nil prevote, even before delivery of A's prevote | On B's nil precommit                |

[DrainTrace](alignment/DrainTrace.tla) records
`power action round phase prevotes signed commits waiting locked applied`.
Phase is Comet's step from Propose (3) through Precommit (6). The two
vote masks retain round 0 entries (A = 1, B = 2). Signed remembers A's
nil precommit. Waiting tracks `TriggeredTimeoutPrecommit`, which can be
true while the step is still Precommit. The last observation follows
expiry of the precommit wait (7). A has entered 42/1 without a lock or
a decision. A new proposal may already be signed and queued.

Both directions cover 24 histories (six orders × two orders × two
weights) and 180 observations. TLC rejects 288 altered histories. The
fixture supplies B's signed nil votes. It covers these two groups of
deliveries in sequence and stops before processing the next proposal.

### Can A still vote for Y after B applies it?

Yes, if A receives the proposal before it learns of the decision.
[TestEtnaLate](comet/testdata/late_test.go) runs two stock consensus states with
separate FilePV and LevelDB stores. A proposes X at 42/0 and waits in
ProcessProposal. X never reaches B. B's own proposal timeout triggers its
nil prevote. The same `wait_vote.py` command compares four deliveries.

| B's power | Route | First events in order           | What A sees in round 1                                     |
| --------- | ----- | ------------------------------- | ---------------------------------------------------------- |
| 2 of 3    | 2     | A prevotes X, then B prevotes Y | Proposal before B applies Y                                |
| 3 of 4    | 2     | B prevotes Y, then A prevotes X | Proposal before B processes its own signed precommit for Y |
| 3 of 4    | 3     | B applies Y, then A prevotes X  | Commit before block parts, no Y proposal                   |
| 3 of 4    | 4     | B applies Y, then A prevotes X  | Proposal before the commit reaches A                       |

Compare routes 3 and 4. On route 3 the
[precommit handler](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2381-L2409)
moves A to round 1. With no Y prevotes, A signs a nil precommit and
[waits for the block](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1637-L1717).
On route 4 A first receives B's earlier nil precommit. Its wait expires,
it checks Y and signs a prevote for Y. Both nodes end with Y applied.
In [Proposal](Proposal.tla), `Decide42` fixes the block and `Learn`
ends A's opportunity to prevote. The witnesses `NoLateDirectApply` and
`NoLateProposal` cover the cases without and with A's prevote for Y.
Go checks the delivery of the block parts separately.

[LateTrace](alignment/LateTrace.tla) records
`power route event first peer_y peer_applied round checked_y applied selected`.
Event 1 observes A waiting with queued inputs. Events 2 and 3 observe B
prevoting and applying Y. Event 4 observes A's first prevote for X.
Event 5 observes A's prevote for Y and event 6 its wait for Y's parts.
Event 7 observes A applying the block (0 absent, 1 X, 2 Y). Round refers
to height 42, using the saved commit after A enters 43. Both applied
heights come from the state stores. The model pairs B's delivery with
immediate application. Go separately checks signatures, including A's
round 1 nil precommit, block hashes, seen commits and ABCI call order.

Both directions cover 24 observations and TLC rejects 199 altered
histories. This comparison uses two local ABCI stubs, a symbolic parent
ID and controlled message and timer delivery. It establishes the call
order for the [Rust app tests](#which-block-does-the-app-commit-after-waiting)
without measuring network or EL latency.

### When do the app and Comet stores agree?

Run the [socket comparison](alignment/wait_wire.py) with both toolchains.
It runs the single-signer test first and then the
[two-node test](#do-both-rust-applications-commit-the-same-block) and
its [successor](#which-signatures-count-for-the-next-block).
The [stock consensus test](comet/testdata/wait_wire_test.go) builds X, signs the
proposal and delivers votes to the stock handlers. The
[Rust handler](alignment/wait_wire.rs) passes the consensus requests to
the pinned app over loopback TCP. A separate Echo after each call
returns the observations made by the app. The test checks the Comet ID,
the EL block hash, the saved response and both signed votes on success.

```sh
python3 alignment/wait_wire.py "$TLA2TOOLS_JAR" --traces
```

Start with mode 7. The sole signer waits twice. In the last four rows,
the same height appears in different stores at different times.

| Event | Observation point                       | Block 42 saved | Finalize response saved | App height | Comet state height |
| ----- | --------------------------------------- | -------------- | ----------------------- | ---------: | -----------------: |
| 5     | FinalizeBlock returned a pending update | Yes            | No                      |         41 |                 41 |
| 6     | Immediately before calling Commit       | Yes            | Yes                     |         41 |                 41 |
| 7     | The app answered Commit                 | Yes            | Yes                     |         42 |                 41 |
| 8     | Comet entered the next height           | Yes            | Yes                     |         42 |                 42 |

The [block executor](https://github.com/cometbft/cometbft/blob/v0.40.1/state/execution.go#L321-L371)
saves the result before calling the app's
[Commit](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L345).
The app advances its anchor to 101 at event 7. The temporary difference
in heights is expected. See the [separate recovery test](#crash-between-saving-a-block-and-saving-comet-state)
for interruptions around Commit.

[WaitWireTrace](alignment/WaitWireTrace.tla) reuses the seven
[inputs](alignment/WaitInputs.tla) with a single signer. It splits the
visible verdict from the prevote. Only the app's Commit takes the shared
`Apply` transition. The extra observations leave the shared protocol state
unchanged. The row is
`mode event result app pending anchor signed saved response comet`.
Event 2 records the verdict and event 3 the prevote. Result 0 denotes
no reply at this observation, 1 success and 2 rejection. Signed tracks
FilePV (0 before the prevote, 1 X, 2 nil, 3 precommit for X). A sole nil
prevote ends the comparison before any saved block or result.

Events 1 and 4 sample a pending poll of the real proposal or finalization
future during a retry. Rust can read the app store at that poll. The
future holds an exclusive borrow of the in-memory pending slot, so the
trace marks that slot as 2 (unobserved). Elsewhere 0 means empty and 1
means occupied. The Go fields for these two samples come from matching
reads before and after each synchronous call. Only the app store is read
inside the pending poll.

Both directions cover seven histories and 40 observations. TLC rejects
329 altered histories. The test uses mock EL and L1 dependencies, in-memory
Comet stores, a temporary app store without fsync and a symbolic parent
part-set header. The fixture maps block 3 to 42 and L1 block 66 to 101.
It calls the stock handlers directly, leaving the receive loop and timers
to the queue test. It stops at the start of 43 and omits that committee,
concurrent peer traffic, background trust refresh and crash durability.

### Do both Rust applications commit the same block?

The [two-node test](comet/testdata/late_wire_test.go) reuses the four
[late deliveries](#can-a-still-vote-for-y-after-b-applies-it) with two
independent [Rust applications](alignment/late_wire.rs) on separate
loopback TCP ports. Rust test helpers build the prefix from 38 through 41. Go
bootstraps each Comet state at 41 with A's signature on a synthetic
parent block ID and part-set header. Stock consensus runs at 42.
The test supplies separate staking snapshots at 40, 41 and 42 to
exercise the H+2 handoff. These inputs omit the contract's 128-block
full-store schedule. The update at 40 adds B at 42 with power 2 or 3.
At 43 B has power 2 in both cases. At 44 only A remains. Go checks the
three validator sets in each Comet state after applying 42.

A proposes X with anchor 67. B proposes Y with the inherited anchor 66.
Both anchors refer to checkpoint 40. A separate Unix control socket holds A's original
ProcessProposal call after the EL answers SYNCING and the app looks up
height 41. B can keep processing messages. On release A retries X.

On route 3 A has no cached verdict for Y. Its FinalizeBlock sends
`newPayload(Y)` before updating fork choice. On route 4 A already sent
`newPayload(Y)` during ProcessProposal. With B at 3 of 4 on route 4,
A saves both signatures and B saves only its own. Both seen commits
verify. Both app stores still contain the parent after FinalizeBlock
and contain identical state for Y after Commit.

The same 24 observations match in both directions and TLC rejects the
same 199 altered histories. The extra checks on EL calls, signatures and
validator sets are fixture assertions. The test uses controlled deliveries,
mock L1 and EL data, temporary LevelDB stores and app files without
fsync. It stops before proposing at 43.

### Which signatures count for the next block?

Look at A's signature for Y on route 4. Both nodes applied 42, but B
saved a commit containing only B's vote. B proposes at 43. Its live
LastCommit can still change during
[NewHeight](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2188-L2219).
The [Go driver](comet/testdata/successor_test.go) varies when it delivers A's
original signed precommit. It leaves B's saved seen commit untouched.

| A's message to B               | A in B's saved commit | A in block 43's LastCommit | A's miss bit |
| ------------------------------ | --------------------- | -------------------------- | ------------ |
| None                           | Absent                | Absent                     | 1            |
| Commit during NewHeight        | Absent                | Commit                     | 0            |
| Commit after B prevotes        | Absent                | Absent                     | 1            |
| Nil during NewHeight (route 3) | Absent                | Nil                        | 1            |

The [Rust fixture](alignment/successor.rs) reads the actual bitmap from
the accepted header on both nodes and again from each committed EL head.
The input for A's seat is a word at Y's EL hash. A holds seat 0 and B
has no seat in this fixture. See [CONS-3.4-7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L112).
Go compares the votes in PrepareProposal, ProcessProposal and FinalizeBlock
against the block, then reads its LastCommit from both stores. Each
Comet AppHash must match the EL hash returned by the Rust test handler
after ProcessProposal. B has exactly two thirds at 43, so its votes
alone cannot decide this block.

[SuccessorTrace](alignment/SuccessorTrace.tla) uses the same
[prefix](alignment/LateInputs.tla) as LateTrace and follows the shared
`Prevote`, `Precommit`, `DecideLater` and `Apply` actions. The projection
adds the prior vote's arrival and the signature flags for this schedule.
It records `power route delivery event saved_a saved_b local_b embedded miss
prevotes precommits b_applied a_applied`. Delivery 0 omits the vote,
1 delivers it before B proposes and 2 after B prevotes. Event 1 observes
both nodes after 42. Event 2 samples the optional delivery. Events 3–8
follow each signature and application at 43, B then A at each step.
The first four signature fields describe A's vote as absent (1),
commit (2) or nil (3). Zero means no longer tracking 42 or no block yet.
The bitmap is unknown (2) until B processes the proposal. Vote masks
count signatures (A = 1, B = 2), independent of weight.

There are ten histories, 76 observations and 765 rejected controls.
The two-node limits still apply. The fixture supplies a fresh finalized
L1 header using the system clock because stock Comet timestamps the votes.
This fixture-only refresh keeps the modeled checkpoint at 40. The test
ends with both apps at 43 and covers the header bit, leaving staking
balances to the contract tests.

### Does one miss change the bond or the snapshot?

With Forge and the protocol dependencies installed, run

```sh
python3 alignment/wait_wire.py "$TLA2TOOLS_JAR" --traces --staking
```

Start with `power=3 route=4 delivery=2`. A prevoted and precommitted Y,
but B proposed at 43 before A's precommit arrived. Both applications
commit a header with bit 0 set. Compare delivery 1, where A's vote
reaches B in time and both applications commit a zero bitmap.

[SuccessorSteps](alignment/SuccessorSteps.tla) drives both the signature
trace and [LastCommitBondTrace](alignment/LastCommitBondTrace.tla).
The latter passes the embedded vote's bit into [ApplyBond](Bond.tla).
On the implementation side the [adapter](alignment/last_commit_bond.py)
passes the observed bitmap per delivery to the
[Forge test](alignment/LastCommitBondTrace.t.sol). Both directions
exercise the pinned [block-start call](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/contracts/layer2/etna/EtnaStaking.sol#L338-L350).

The table assumes A starts at zero consecutive misses. The test uses
one occupied seat, a minimum stake of one voting-power unit, and a 10% deduction
at each positive multiple of `missLimit`. The amounts are token base units.

| Policy | Miss limit | Release limit | Initial stake | Result at 43 for bit 1                       |
| ------ | ---------: | ------------: | ------------: | -------------------------------------------- |
| 1      |      3,600 |        10,800 | 1,500,000,000 | Count 1, no deduction                        |
| 2      |          1 |        10,800 | 1,500,000,000 | Pay 150,000,000 and keep seat                |
| 3      |          1 |             1 | 1,500,000,000 | Pay 150,000,000 and release at the limit     |
| 4      |          1 |        10,800 | 1,000,000,000 | Pay 100,000,000 and drop below minimum stake |

For a set bit, policies 3 and 4 clear the live seat and count immediately.
The candidate snapshot still lists A through 127. The contract updates
the snapshot height each block and replaces its members and total stake
at the full store at 128. A zero bit keeps all four bonds unchanged.
The rows record `mode power route delivery step bit count held eff paid
word snapshot full total weight`. Compare the live key-to-seat word
with the saved voting power at 43 and 128.

The ten signed schedules and four policies give 40 histories, 200
observations and 461 rejected controls. Each run restores the state
after registration at 41, where A already holds seat 0. The first full
store records A at 42. Both observed blocks use generation 0. After 43 the contract
receives zero bitmaps through 128, including every intervening call.
This checks the transition from header to contract accounting with
controlled preconditions. The mock EL does not execute this ledger,
and these balances do not determine the two-node fixture's committees.

### Which seat does the client charge after a replacement?

Run the same `--staking` command and look for `RosterWait`. Start with
`profile=3 power=3 route=4 delivery=2`. A signed at 130. Its signature
arrived too late for B's proposal at 131. The **snapshot** still gives
A voting power. The **live mapping** no longer gives A a seat. A
received no miss and neither did C, the new occupant.

The [Forge fixture](alignment/RosterWireTrace.t.sol) starts at 126. The
first snapshot at 127 is empty. The initial stake threshold is
`U256::MAX`, so the client skips the candidate read and records this
reason for using the fallback keys at 129. A and B register after the
call at 127. At 128 the anchor lowers the threshold to 1 and the full
snapshot selects both starting at 130. Every subsequent block start
through 131 advances the snapshot height and retains both records.
[Rust](alignment/roster_wire.rs) installs the 258 raw snapshot words
and the live words for A, B and C at the corresponding EL hashes in both
apps. The [Go driver](comet/testdata/late_wire_test.go) checks that the validator
hashes from 128 and 129 agree with the sets for 130 and 131. It checks
the stored sets again after each commit.

| Profile | A's seat after 130 | If the LastCommit in 131 lacks A's block vote                                              |
| ------- | ------------------ | ------------------------------------------------------------------------------------------ |
| 1       | 0                  | Bitmap 1. A has one consecutive miss. The limit is 3,600.                                  |
| 2       | 1                  | Bitmap 2. The limit is 1. A pays 100,000,000, falls below the minimum and releases seat 1. |
| 3       | None               | Bitmap 0. A exits after the call at 130 and C takes seat 0.                                |

All three outcomes use the same staking rule. When A's block vote
arrives before the proposal, all three bitmaps are zero. A nil vote
counts like an absent vote. Only A can miss in these deliveries.
The [adapter](alignment/roster_wire.py) supplies all reachable bitmap
branches from the same parent. Each app selects a branch using its
checked header before FinalizeBlock. The accounting columns follow
A's committed height, so event 7 still shows A's parent state.
The test reads A's original seat counter even after release in profile 2.
In profile 3 it reports the reused counter under C. The 30 schedules
compare 228 observations and exercise 464 negative controls.

The [projection](alignment/RosterWireTrace.tla) maps 42–44 to 130–132.
It uses the same [proposal](Proposal.tla), [quorum](Committee.tla)
and [stake](Bond.tla) transitions. The first column is the profile,
followed by the 13 successor fields above in absolute heights. Here
bitmap 3 means unobserved. The remaining fields are `b_power child_b
child_a full word_a word_b word_c eff count_a count_b count_c paid
exit_height snap units`. The child flags describe A's signature in
each node's saved commit at 131. Zero means that node has yet to
commit. A seat word is 0 for absent, 1 for seat 0 or 257 for seat 1.
`units` is the total snapshot stake divided by 1,000,000,000.

With voting power 3 of 4, B can precommit at event 5 before A prevotes
at event 4. B saves its own precommit alone. A saves both. At exactly
2 of 3, B needs A's vote and both nodes save both signatures. Compare
the model witnesses `NoHeldMajority` and `NoBothNeeded`. In
`NoThreeAhead` the model also allows B to decide through 132 while A
waits at 129. These two-app schedules resume A before proposing 131.

The test uses actual contract calls with staged transactions, a mock
EL and L1, Rust helpers through 129 and stock consensus at 130 and 131.
The transactions and storage are external fixture inputs. The mock EL
does not execute the registration or exit transactions or recompute a
state root from the Forge ledger.

### Can B commit three blocks while A waits for its EL?

Yes, in the 3-of-4 fixture. In `RosterWait` look for `waiting proposer`.
Start with `profile=2 route=4 ahead=2`. The same ABCI call on A stays
pending while B commits Y at 130, then proposes and commits 131 and 132. The [driver](comet/testdata/late_wire_test.go) uses the stock proposer
priorities and delivers B's own signed votes. A's original proposal
is still its only signature at 130. A queued vote and timeout remain
unprocessed until the call returns.

| Event       | A stored  | B stored | B's observation in profile 2                                                                 |
| ----------- | --------- | -------- | -------------------------------------------------------------------------------------------- |
| 3           | 129       | 130      | B has committed Y. A still holds seat 1.                                                     |
| 8, 9 at 131 | 129       | 130      | The signed votes refer to a block with bitmap 2. The committed balance is unchanged.         |
| 10 at 131   | 129       | 131      | The charge is 100,000,000 and A releases its seat.                                           |
| 8, 9 at 132 | 129       | 131      | A's signature is absent again. The previous state has no seat for A, so the new bitmap is 0. |
| 10 at 132   | 129       | 132      | B retains the same full snapshot and the cumulative charge stays at 100,000,000.             |
| 4, 5, 7     | 129 → 130 | 132      | A returns, votes for X, inspects Y and commits the same Y that B stored.                     |

In profile 1 the two bitmaps are 1 and 1. A's consecutive count
reaches 2. In profile 3 both bitmaps are 0 and C's count stays at 0.
The [projection](alignment/AheadTrace.tla) uses the same
[voting steps](Finalization.tla) as the `NoThreeAhead` witness. It
applies the [staking rules](alignment/RosterSteps.tla) at B's committed
height. The [adapter](alignment/ahead.py) keeps the committed branch
until the next Commit, even when it can already see the next header.

Inputs are the profile, the delivery route and the number of additional
blocks B attempts before release (1 or 2). On route 3 A receives the
round-one decision and then the block parts without a signed proposal.
On route 4 A checks the proposal before the deciding precommit reaches it.
Events 1–7 and the next
seven columns use the two-node format above with absolute heights.
Events 8, 9 and 10 record B's prevote, precommit and commit. The next
fields are `child embedded miss prevotes precommits seen_b b_power`.
`seen_b` is the flag for A in B's saved child commit. The remaining
fields from `full` through `units` describe B's committed ledger.
The 12 histories compare 126 observations. Each group of at most
240 negative controls includes all 12 original histories.

The shared checkpoint remains 128 and the fixture allows four
unsettled blocks. These schedules end when A commits 130. They do
not establish automatic catch-up, progress beyond 132, a real EL
execution of the fixture transactions or a bound on wall-clock time.

### How does A apply the two blocks it missed?

Run the same `--staking` command and find `RosterWait` with `catch-up`.
The [Go test](comet/testdata/catchup_test.go) holds B at 132 and delivers the
original signed messages to A. At each height it compares the saved
CometBFT state, block and FinalizeBlock request with B's. The
[Rust test](alignment/late_wire.rs) also compares the committed app
states at **each** of 130, 131 and 132.

Read `profile=2 route=4 path=2` first. The profile and route have the
same meaning as in the previous example. The path gives the order in
which A receives the messages at each subsequent height.

| Path | 131 arrives first as | 132 arrives first as | A's signed precommits |
| ---- | -------------------- | -------------------- | --------------------- |
| 1    | Proposal             | Proposal             | Block, block          |
| 2    | Proposal             | Deciding vote        | Block, nil            |
| 3    | Deciding vote        | Proposal             | Nil, block            |
| 4    | Deciding vote        | Deciding vote        | Nil, nil              |

On path 2 A signs the block at 131 and saves both signatures. B has
already built 132 with **only its own signature** for 131. The two
saved commits can differ without changing either block. A sees B's
deciding vote for 132 before it receives the parts, so it signs nil.
The driver never delivers this nil vote to A's own vote set. The saved
commit on A shows A absent for 132. This run ends at 132. To compare a
nil signature, a saved commit and the next block's embedded vote, use
path 3 at 131 and inspect the header at 132.

The [ABCI observer](alignment/successor.rs) checks when the work
happens. With a proposal, ProcessProposal sends exactly one NewPayload
for the accepted header hash and no fork choice update. FinalizeBlock
reuses the result. Without the proposal, FinalizeBlock
reads the seat at the committed parent hash, checks the bitmap and
executes the payload. Both paths update fork choice. Only Commit
advances the stored app state. In profile 2 the bitmap in 131 is 2
and the one in 132 is 0. The seat was released at 131.

The previous model selected the next voting height from the network
decision alone. It excluded a local vote for 131 once B was at 132.
[Finalization](Finalization.tla) now uses A's applied height in this
retained 1+3 committee. A late block signature leaves the earlier
decision intact. A nil precommit can go straight from an unsigned
height to a saved precommit at 44/0 in [Signer](Signer.tla). It adds
no block voting power. The [projection](alignment/CatchUpTrace.tla)
freezes B's headers and saved flags before A receives either child.

After the three inputs each row contains `event height applied
peer_applied parent_a embedded miss prevote precommit checked seen_a
seen_b`, then the ledger columns from `full` through `units` for A.
Event 1 starts the height. Event 2 records the block prevote when
there is a proposal. Event 3 records the signed precommit. Event 4
records durable application. Compare `parent_a` (A's saved flag for
itself in the parent) with `embedded` (the flag in the child's
LastCommit). The last two flags refer to A in each node's saved
commit for the current height. Zero means unobserved for flags, 3
means unobserved for the bitmap.

The 24 schedules produce 168 observations and 1,744 negative controls.
Delivery is explicit. These runs exercise the consensus handlers,
without measuring peer discovery, gossip, block sync or time to recover.

### When can A propose again after catching up?

Find `RosterLimit` in the same `--staking` output. At 132 both apps
have committed four blocks above checkpoint 128. With the fixture
limit of four, 133 needs a witness for at least 129 (BACKP-6.4-1/8/12).
The [driver](comet/testdata/limit_test.go) checks that stock CometBFT selects A
for round zero. The [app observer](alignment/limit.rs) restores the
default anchor interval and hold time for this probe. Height 133 is
off interval and the inherited anchor is still fresh.

Compare `profile=1 route=4 path=2` with each value of the fourth input,
`order`. The [projection](alignment/LimitTrace.tla) uses the same
[catch-up steps](alignment/CatchUpSteps.tla) as the previous example.
It observes the following five events without adding a vote at 133.

| Event | L1 and worker observations           | A sees finality first (1) | B sees finality first (2) |
| ----- | ------------------------------------ | ------------------------- | ------------------------- |
| 1     | Checkpoint 128                       | Placeholder               | Placeholder               |
| 2     | Landing 129 included                 | Placeholder               | Placeholder               |
| 3     | One finalized view reaches 129       | A accepts, B rejects      | Placeholder               |
| 4     | Both finalized views reach 129       | Both accept               | Both accept               |
| 5     | Both workers match the record at 129 | Both accept               | Both accept               |

A placeholder has zero transactions. Both apps reject it. For order 1,
B initially reports `anchor_not_final`. The driver resubmits the same
serialized ProcessProposal request once B sees finality. Both apps
accept before either worker fetches the full record. Each accepted
call rechecks the finalized number, canonical L1 hash and EL ancestor
at 129, then executes exactly one NewPayload for the candidate hash.
Neither app updates fork choice. The committed checkpoint stays at 128.

Until the poll the app remains ready for its last known target, 128.
The model's `Trusted` predicate compares the last match to the latest
finalized view and becomes false on A when that view advances. The
comparison uses both heights and leaves signer admission out of scope.
The height shift of 88 applies to L2 observations. L1 block numbers
and the switch history are local to each fixture.

After the inputs each row records `event height_a height_b checkpoint
included final_a final_b matched_a matched_b prepared verdict_a verdict_b
embedded miss`. The finalized and matched columns contain L2 heights.
`prepared` counts the transactions in the candidate under test, including
when it is replayed. Verdict 1 means accept and 2 means reject.
`embedded` is A's flag for 132 in the candidate's LastCommit (1 absent,
2 commit). A's accepted EL header supplies `miss`, with 3 reserved for
no accepted header. On path 2 A is absent, so profile 1 sets bit zero.
Profiles 2 and 3 have already released or replaced A's seat.

There are 48 schedules, 240 observations and 3,360 single-row controls.
This checks proposal handling with explicit deliveries and mock L1 and
EL responses. It ends before signing or committing 133. It makes no
claim that a live consensus round resubmits a rejected candidate.

### Can both nodes sign after the pause?

Yes, under the deliveries below. Start from the same 24 catch-up histories
in a fresh run. In each one the [Go driver](comet/testdata/progress_test.go)
uses the stock round-zero proposer, A at 133 and B at 134. They supply
different parent commits. At 133 A can include its own vote for 132
even though B decided that height without A. At 134 B includes its
in-memory commit for 133. The driver verifies each saved and embedded
commit against the parent validator set and the actual signatures.

Run the [comparison](alignment/progress.py) on its own with

```sh
python3 alignment/wait_wire.py "$TLA2TOOLS_JAR" --signed-only --traces
```

The full `--staking` run includes it too. Find `RosterProgress` and compare
the rows for `profile=1 route=4 path=2` with the fourth input, `schedule`, set
to 1 and 2 first. All runs use the same limit of four (BACKP-6.4-1/8/12).
Finalizing checkpoint 129 and adopting its anchor permits 133. Block 134
needs checkpoint 130. For each height the driver asks for an unsigned
candidate while only inclusion is visible. It checks the placeholder,
unchanged signing files and unchanged Comet stores before starting the
real round. No rejected signed request is resubmitted. The table shows
schedules 1 and 2.

| Event | Observation at each height                                            | Prevotes | Precommits |
| ----- | --------------------------------------------------------------------- | -------- | ---------- |
| 1     | Inclusion alone. The proposer has no usable candidate.                | None     | None       |
| 2     | The proposer signs a proposal and a prevote after seeing finality.    | Proposer | None       |
| 3     | The other node checks that same block and signs.                      | Both     | None       |
| 4     | B receives its own prevote with power 3 of 4.                         | Both     | B          |
| 5     | A receives B's prevote.                                               | Both     | Both       |
| 6     | B receives A's precommit followed by its own. Only B has applied.     | Both     | Both       |
| 7     | A receives those two precommits in the same order. Both have applied. | Both     | Both       |

For schedule 1, A sees finality at 129 before B. B sees it between events
2 and 3, before delivery of the proposal. Both see 130 before B builds the
next block. Neither worker polls during these rounds. For schedules 2–10 both nodes see
each landing as finalized and match its full record before the proposal.
The [Rust observer](alignment/progress.rs) checks the anchor witness, the
local finalized L1 and canonical hash, the EL ancestor and the candidate
header. It separates execution during ProcessProposal, fork choice during
FinalizeBlock and publication of the new app state by Commit. Each new
anchor advances the retained floor by one. The observer saves independent
copies of the earlier records to check the old worker target after pruning.
The test store writes files with fsync disabled.

After the inputs, each row gives `event height proposer applied_a applied_b`,
`cut_a cut_b final_a final_b target_a target_b ready_a ready_b`, then `embedded miss`,
`prevotes precommits seen_a seen_b live_b`, `rpc_a canonical_a rpc_b canonical_b`
and A's staking fields. The cuts come from committed anchors. Finalized
values and worker targets are L2 heights.
Each ready flag reports whether the app has matched its last observed
target. An installed key can still sign while the worker knows only 128.
For the proposer and signed vote sets A is 1, B is 2 and both are 3.
The saved flags refer to A at the current height, with zero until Commit.
While B's applied height is 133, `live_b` reports A's flag in B's
in-memory commit for that height. It is zero at other heights and while
B has no consensus object. A zero worker target means no target yet.
The embedded flag refers to A at the previous height. One means absent
and two means commit. Bitmap 3 means no accepted header yet.

Schedule 1 adds three worker observations after 134. Both app stores have
pruned 128 and 129. The [worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L186)
can read 130 directly. A temporary failure reading the slot 257 record
leaves the new target visible at A before it can verify the Comet hash.
The shared model keeps the last matched checkpoint during this wait.
The projection records the pending read separately.

| Event | A target | A ready | B target | B ready | Worker action                               |
| ----- | -------- | ------- | -------- | ------- | ------------------------------------------- |
| 7     | 128      | Yes     | 128      | Yes     | Neither worker has polled.                  |
| 8     | 130      | No      | 128      | Yes     | A cannot read the full record.              |
| 9     | 130      | No      | 130      | Yes     | B checks both hashes at 130.                |
| 10    | 130      | Yes     | 130      | Yes     | A retries at the same L1 block and matches. |

No worker step changes the committed history, performs a new fork choice
or advances either signer.

The [projection](alignment/ProgressTrace.tla) fixes delivery for the
socket comparisons. [RosterProgress](RosterProgress.cfg) explores other
interleavings under the shared `Next`, including B deciding with its own
precommit alone. A new round starts with both nodes caught up. The model
separates local finalization from Commit at 133 and applies 134 in one
step. The progress condition starts only once a usable checkpoint is
finalized. The model assumes fair internal work and places no deadline on
external finality, worker polling or message delivery in a live network.

### Whose commit does 134 confirm?

Schedules 3 and 4 change only the delivery of A's signed block precommit
at 133. At event 5 both validators have signed. B has three quarters of
the voting power, so either node can commit on receipt of B's vote alone.
At events 6 and 7 the driver withholds A's vote from one recipient through
the start of the next round. No late vote is delivered in these runs.

| Schedule | A saved at 133 | B saved at 133 | B embeds at 134 | Miss bitmap at 134 in profile 1 |
| -------- | -------------- | -------------- | --------------- | ------------------------------- |
| 2        | A and B        | A and B        | A and B         | 0                               |
| 3        | A and B        | B only         | B only          | 1                               |
| 4        | B only         | A and B        | A and B         | 0                               |
| 5        | A and B        | B only         | A and B         | 0                               |
| 6        | A and B        | B only         | B only          | 1                               |
| 7        | A and B        | B only         | B only          | 1                               |
| 8        | A and B        | B only         | A and B         | 0                               |
| 9        | A and B        | B only         | B only          | 1                               |
| 10       | A and B        | B only         | A and B         | 0                               |

At 134 both nodes keep their original `LoadSeenCommit(133)`. Both
`LoadBlockCommit(133)` results now equal the commit in block 134.
The signed set, the locally observed quorum and the successor's commit
are separate observations. Both validators sign 133 before the restart
steps in schedules 7–10.

Schedule 4 is a synthetic control. The driver takes A's signed vote from
its internal queue and delivers it to B before A processes it. Stock
CometBFT [queues the vote locally](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2546)
and [gossips from the local vote set](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/reactor.go#L972).
The control isolates which copy the handlers use. It does not establish
that normal gossip can produce this order.

Schedules 5 and 6 start like schedule 3. At event 11 B receives A's
actual signed precommit for 133. The driver sets no wall-clock deadline
and uses `SkipTimeoutCommit=false`.

- In schedule 5 delivery follows event 1 at 134. B is still at `NewHeight`.
  Its in-memory flag for A changes from absent to commit. B includes both signatures.
- In schedule 6 delivery follows event 2 at 134. B has already signed the
  proposal and prevote. Its flag for A stays absent. The block stays unchanged.

The [previous-height vote handler](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2186-L2202)
checks the consensus step. The [proposer](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1316-L1342)
uses that live commit. Event 11 is a step in the trace projection. The
shared model's decided block, signed votes and applied height stay fixed.

In profile 1, A still holds a seat. On paths 2 and 4 the absent vote at
132 raises its consecutive miss count from two to three at 133. On paths
1 and 3 the count resets to zero. With schedules 3, 6, 7 and 9 it reaches **four or
one** at 134 even though the current bitmap is the same. With any other
schedule it resets to zero. In profiles 2 and 3 A has already released
or vacated its seat, so omitting A does not charge another member.

The [Forge fixture](alignment/RosterWireTrace.t.sol) executes both 134
bitmaps from each of the two 133 posts. For bitmap zero it checks that
all 271 observed fields agree. The [comparison](alignment/roster_wire.py)
keeps the parent bitmap with every 134 result. It shares Rust input only
when all three key slots and all 258 snapshot words agree. This gives
47 contract observations and 45 distinct client inputs.

The signed comparison covers 240 histories and 3,912 observations. Among
19,760 negative controls, the reverse check swaps entire 134 histories
between schedules 3 and 4. It also exchanges the suffix starting at WAL
replay between schedules 7 and 8 and between 9 and 10. Each continuation
is valid on its own, but only one follows B's inputs.
To bound parser memory, each reverse batch
includes the original histories for its controls. The runner checks that
every original history was admitted.

### What does the commit RPC return for 133?

At every observation the [driver](comet/testdata/progress_rpc_test.go)
calls the stock [CometBFT commit handler](https://github.com/cometbft/cometbft/blob/v0.40.1/rpc/core/blocks.go#L153-L175)
on each node's block store. The query height stays at 133. The
[observer](comet/testdata/progress_test.go) checks the returned header,
block ID, commit signatures and `CanonicalCommit` flag against each local tip.

- At tip 132 the handler rejects the future height. The trace records
  `0 0` for this error.
- At tip 133 the handler returns the locally saved commit. An update
  to B's live vote set leaves this response unchanged.
- At tip 134 the response comes from the successor's `LastCommit`.
  Both tips refer to the same block hash at 133.

Each pair below gives A's vote flag (1 absent, 2 signed) and the canonical
flag (1 once this node has committed the successor). All events are at 134.

| Schedule | Event | A response | B response | Observation                                  |
| -------- | ----- | ---------- | ---------- | -------------------------------------------- |
| 5        | 11    | `2 0`      | `1 0`      | B adds A's vote in memory.                   |
| 5        | 6     | `2 0`      | `2 1`      | B confirms both signatures.                  |
| 5        | 7     | `2 1`      | `2 1`      | A confirms the same pair.                    |
| 6        | 11    | `2 0`      | `1 0`      | A's vote arrives after proposal and prevote. |
| 6        | 6     | `2 0`      | `1 1`      | B confirms only its own signature.           |
| 6        | 7     | `1 1`      | `1 1`      | A now reports only B's signature too.        |

Under [CONS-3.4-7a](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L112)
the [Rust app](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/last_commit.rs#L22-L44)
uses the ABCI last commit and the parent's seat mapping to compute the miss
bitmap. The RPC call only observes the store. Its canonical flag says nothing
about L1 settlement. Calls run between controlled events. HTTP transport
and reads concurrent with writes are outside this check.

### Does rebuilding consensus keep the late vote?

Both runs start like schedule 5. B saves a quorum at 133 before A's vote
arrives. B then receives A's signed precommit during `NewHeight`. Before
any proposal is signed at 134, the [driver](comet/testdata/progress_replay_test.go)
closes B's state and block databases, reopens the same files and reloads its
signing file. It rebuilds consensus using the state read from disk.

| Event at 134 | Observation                                         | Schedule 7 | Schedule 8 |
| ------------ | --------------------------------------------------- | ---------- | ---------- |
| 11           | B receives A's vote                                 | A and B    | A and B    |
| 12           | B reopens both stores and restores the saved commit | B only     | B only     |
| 13           | Consensus replays the log                           | B only     | A and B    |
| 2            | B signs the proposal                                | B only     | A and B    |

The [block store](https://github.com/cometbft/cometbft/blob/v0.40.1/store/store.go#L66-L94)
caches commits. Reopening it forces the first [read at 133](https://github.com/cometbft/cometbft/blob/v0.40.1/store/store.go#L329-L356)
to use LevelDB. The driver checks the [state](https://github.com/cometbft/cometbft/blob/v0.40.1/state/store.go#L155-L181),
block ID and saved signatures against their values before closing the stores.
It does not bootstrap either database again.

The [stock constructor](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L175-L193)
initializes the live vote set from the [saved commit](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L595-L644)
with vote extensions disabled. The driver records B's own precommit,
the [end marker](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1790-L1800)
and the later peer vote. It flushes and closes the write-ahead log (WAL)
and reopens a copy. Both copies include the end marker for 133 and the
`NewHeight` step at 134. Schedule 7 ends just before the vote record.
Schedule 8 includes it. [Replay](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L120-L165)
runs before the round-zero timeout. Through event 13 both runs still
report only B for the commit query at 133. Neither reconstruction nor
replay changes the saved signing state.

The driver selects a log boundary in each independent run. The comparison
uses signer flags across runs. Each run checks its own timestamps and
signatures against its own records. B receives no further copy of A's vote.
Both ABCI apps stay open in schedules 7 and 8. This is an orderly database
reopen. It does not test a process crash, power loss, the launcher or the
ABCI handshake.

### Does reopening the app restore checkpoint trust?

No. The committed head survives, but the Rust worker starts without a
matched checkpoint. Compare schedules 7 and 9, then 8 and 10. Each pair
uses the same WAL boundary. In 9 and 10 the [Go driver](comet/testdata/progress_cold_test.go)
also asks the [Rust fixture](alignment/progress.rs) to construct a fresh
application on the same store and run [startup alignment](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/info.rs#L53-L92).
The test retains the external L1 and EL views and the ABCI socket.

After event 11, B reopens both CometBFT databases. Before constructing
consensus again at event 12, the driver reads the actual ABCI `/status`
response after each of three additional steps. These event numbers
identify actions. Their order in the trace is 11, 14, 15, 16, 12, 13.

| Event | B's worker                                           | Status        | Target | Ready |
| ----- | ---------------------------------------------------- | ------------- | ------ | ----- |
| 14    | Fresh application, before its first poll             | `acquiring`   | None   | 0     |
| 15    | Checkpoint 129 observed, slot 257 record unavailable | `catching_up` | 129    | 0     |
| 16    | Same finalized L1 block, record available            | `ready`       | 129    | 1     |

The head stays at 133. Checkpoint 130 is included but has yet to finalize.
The [worker](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/crates/abci/src/app/trust.rs#L123-L186)
matches the record at 129 against retained history. B has no live vote
set during these steps. The test still calls the commit handler directly
on the reopened block store. This does not imply an HTTP server is running.

Removing all three steps reproduces the observations of the matching
warm restart, including its final state. The reverse check requires TLC
to reject that shorter trace under schedule 9 or 10. It also checks for
premature changes to the anchor and the commit's canonical flag at each
of the three steps.

Only after event 16 does the fixture run the [stock handshake](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/replay.go#L246-L274).
The app's `Info` response matches the stored height and app hash, so the
handshaker replays zero blocks. This is separate from replaying consensus
messages at event 13. The signing file remains unchanged. As in 7 and 8,
only the run retaining the peer vote in the WAL includes it in 134.

Before the handshake, a [separate launcher test](alignment/testdata/progress_gate_test.go)
loads B's saved signing state at 133. It passes the four captured
`/status` replies, including the one before the restart, through
[`keyMustWait`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/taiko-client-rs/tools/etna-comet/start.go#L201-L225).
Here the app head covers the last signed height, so the decisions
match the worker's readiness flags (allow, wait, wait, allow).
The driver controls polling and attaches FilePV directly after the
handshake. For a restart through the launcher itself, see
[key admission](#when-does-a-restarting-validator-get-its-key).

## Assumptions and limits

The signing and trust rules follow [Etna SPEC at `7de6b358ee`](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md),
CONS-3.4-16, RECOV-8-14 through 16, §§8.2 and 8.4, and SYNC-9-4 through 10.
Compare the [recovery](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/rules/vectors/8.md#recov-8-14),
[signing](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/rules/vectors/8.2.md) and [key admission](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/rules/vectors/9.md#sync-9-10)
vectors. The earlier consensus fixtures use [the same revision of the consensus and committee
rules](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md)
for CONS-3.3-4/5, CONS-3.4-6, COMM-4.3-1/9/13 and BACKP-6.4-1/8.

The standard alignment runs use local FilePV and mock EL and L1 responses.
The optional [devnet comparison](#repeat-the-checkpoint-sequence-on-a-local-devnet)
uses alethia-reth and Anvil. Coverage excludes remote signing, exhaustive
EL capability negotiation, every startup retry and the full recovery unwind.
Client unit tests and trace comparisons provide separate evidence.

- At 42, the checkpoint vote fixtures above separate the two signatures
  and stop before decision. The queue projection also separates round 0
  precommits. In the shared model's other fixtures at 42, honest participants
  and timely delivery in the successful round allow
  a [strict block prevote quorum](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L1498-L1511)
  to stand for its matching precommits and decision. Those fixtures
  keep signing eligibility stable between these steps. More than two thirds
  prevoting without a block quorum permits nil precommits
  and a [round change](https://github.com/cometbft/cometbft/blob/v0.40.1/consensus/state.go#L2362-L2410).
  At 43 and 44, prevote, precommit and decision are separate steps.
  RosterProgress also separates these steps at 45 and 46.
  Initial application usually combines FinalizeBlock and Commit through 44.
  FallbackKeys separates the calls at 42 and in the restart fixtures at 44.
  FallbackHandover and the rotation scenarios separate them at 45
  after an external decision. From 46 onward, the rotation scenarios model
  responsive voters in a fixed delivery order and combine both application
  calls except at the interruption in SnapshotRelease at 54.
  CommitteeRotation ends at 49. SnapshotBoundary, SnapshotReplay and
  SnapshotRelease end at 55. StakeSwitch and MissEligibility start at 44 and end at 57.
  SeatTurnover, SeatRefresh, MissRelease, MissReturn and MissRetry each cover model heights 44 through 61.
  The app also probes the next proposal without a vote in the snapshot replay tests.
  ParentReplay and ReplayRestart separate both calls on replay from the first Info through 45.
  CommitRefresh, CommitReplay, CommitStorage, ExecutionRetry and ParentRecovery separate the calls at 45.
- Internal work is bounded. Weak fairness schedules continuously
  enabled internal work, including modeled vote delivery. External recovery is
  optional. Missing replies can leave the state unchanged indefinitely.
- Submissions are optional external steps. `VerdictAtL1` checks a symbolic
  proof by comparing the submitted packet with the authenticated packet,
  generation and stored parent. Block identities stand in for ordered blob
  contents. The model assumes valid L1 references and capacity bounds and
  omits proof backends, blob encoding and hash computation. Inclusion and
  local observation of finality are separate steps.
- RecoveryRace covers one generation change at 41. It assumes the owner calls
  `recover` and models expiry as an event. The [DAO's preflight checks
  before authorization](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L495)
  (RECOV-8.1-6), scheduling, ruleset updates, repeated recoveries and
  verifier-failure rollback are outside this bound. The separate
  [rejoin comparison](#recovery-with-a-live-launcher-and-three-peers)
  follows two successful recoveries with and without a nonce invalidation.
- The atomic `Activate` action samples generation and trust together.
  Admission and FirstVote separate the cached trust check from the worker's
  observation of L1 and from startup with FilePV. Each covers one landing or one
  generation change. `c.revoked` removes public trust and app-side
  signing eligibility. [ShutdownRace](#votes-between-abci-disconnect-and-launcher-exit)
  separately checks votes using the installed key and an earlier verdict.
  The model still allows delivery and application of decisions. It omits
  shutdown timing and polling latency. GenerationExit, CheckpointExit, ShutdownRace, ProposalRefresh,
  CommitRefresh and CommitReplay separate a fatal
  poll from launcher exit under the worker and L1 assumptions above.
- Only SignerRestart separates the precommit write from delivery at 44.
  It covers one restart. The signing file, store identity and owner match
  are inputs. An uncertain file leaves signing disabled. The model assumes
  one active copy of a key and omits disk failures and WAL contents.
  [LIMIT-12-37](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L681) explains why the original stores alone
  cannot guarantee restoration of a lock across rounds.
- Height 42 and WalReplay's 44 can advance to round 1. Only WalReplay
  tracks a lock across rounds. Header parsing, witness proofs, freshness
  arithmetic, proof generation, arbitrary earlier rounds and network timing
  are outside this bound. ParentRecovery covers one absent historical state
  during startup. General pruning and live acceptance remain open.
