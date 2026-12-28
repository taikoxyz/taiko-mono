# Etna transition coverage

Use this inventory to pick a review or a next test. The scope is the observable behavior in the
[pinned Etna SPEC](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md).
It excludes forced inclusion, proof construction, cryptography and arithmetic inside the proofs.
The voting assumption is **strictly less than one third of voting power** faulty.
The model explores small, fixed instances. One instance can cover several rows.

## How to read the two columns

The levels below describe the strongest evidence for a representative path in each row.
They give each area equal weight for planning. They do not measure the fraction of all
possible states, code lines or correctness obligations covered.

| Level | Model                                                                                                    | Code comparison                                                                                                                                        |
| ----- | -------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 0     | No dedicated transition                                                                                  | No comparison for that path                                                                                                                            |
| 1     | A boundary or an input is represented                                                                    | A related component or shared rule is exercised                                                                                                        |
| 2     | Success and failure paths have explicit outcomes                                                         | A named path runs both ways with intermediate observations and checks that detect changed observations                                                 |
| 3     | The main ordering choice is explored with reachable examples and a checked ordering or progress property | The main alternatives, including failure and recovery, also run across the actual component boundaries with separately chosen implementation schedules |

## Review by behavior

| Measure | Score | Areas at level 2 or above | Areas at level 3 |
| ------- | ----: | ------------------------: | ---------------: |
| Model   | 37/39 |                     13/13 |            11/13 |
| Code    | 33/39 |                     13/13 |             7/13 |

The code score for reconstruction uses [HTTP retrieval and EL replay](alignment/remote_archive.py).
A fresh EL waits through a missing publication and a stale response before it
executes the suffix. The separate [snapshot comparison](alignment/snapshot_archive.py)
still uses a local database copy. Public distribution remains untested.

For proof availability, the ordering check now covers both an earlier competing
landing and a terminal capacity error followed by external restart. The code
comparison stays at level 2. The live host receives controlled worker failures,
and the competing account uses a test verifier. A successful proof from an
independent worker remains open.

For consensus history, level 3 applies to retained headers, commits and
block-pool recovery across an offline prune. It excludes evidence adjudication
and any pruning concurrent with block production.

For upgrades, level 3 applies to a binary restart in the same signing
domain. Both builds support only ruleset 0. The comparison covers a pause
or continued operation after cancellation. It cannot establish execution
under a future ruleset.

| SPEC and behavior                                   | Model | Code | Example evidence                                                                                                        | Next gap                                                                  |
| --------------------------------------------------- | ----: | ---: | ----------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| §3.1–3.4 Proposal, vote and decision                |     3 |    2 | [ProposalWait and FinalizeHandover](alignment/wait_vote.py)                                                             | More rounds and deliveries across a handover                              |
| §§3.3, 9 Anchor and checkpoint trust                |     3 |    3 | [Cold finalization via HTTP](alignment/anchor_rpc.py) and [checkpoint checks](alignment/client.py)                      | Delay the L1 backend during live consensus with a real EL                 |
| §§4.1, 4.3 Committee and fallback activation        |     3 |    3 | [Committee switch](alignment/rotation.py) and [delayed validator return](alignment/handover_delay.py)                   | Delay individual votes without stopping the validator                     |
| §4.2 Misses, release and return                     |     3 |    2 | [MissRetry](alignment/retry.py) and [seat changes](alignment/devnet.py)                                                 | Repeat with delivery delays across successive full stores                 |
| §4.4 DAO forfeiture                                 |     2 |    2 | [ForfeitTrace](alignment/forfeit.py)                                                                                    | Include governance delivery and the later withdrawal                      |
| §§5.1–5.3 Payload publication and EL reconstruction |     3 |    3 | [HTTP archive and fresh EL](alignment/remote_archive.py) and [snapshot replay](alignment/snapshot_archive.py)           | Exercise Beacon retrieval and multiple blobs per publication              |
| §§6.1, 6.3 Landing and overlapping batches          |     3 |    2 | [Settlement and RecoveryRace](alignment/check.py) and [competing landings on Anvil](alignment/overlap.py)               | Follow the same landing through client trust refresh after restart        |
| §§6.2, 6.4 Proof availability and backpressure      |     3 |    2 | [Pressure and retries](alignment/supply.py) and [Raiko2 host through the Inbox](alignment/proof_service.py)             | Complete a successful proof with an independent worker and verifier       |
| §8 Halt, recovery authority and generation switch   |     3 |    3 | [Same-home interruptions](alignment/interrupted.py), [cutover](alignment/cutover.py) and [rejoin](alignment/rejoin.py)  | Interrupt after retirement and before creation of the new home            |
| §§5.4, 9 Join, catch-up and rejoin                  |     3 |    3 | [Two landings](alignment/resume_chain.py) and [join with a pruned peer](alignment/pruned_join.py)                       | Observe peer selection when all available sources temporarily lack a body |
| §9.1 Consensus history, WAL and app restart         |     3 |    3 | [Store and block pool](alignment/pruned_peer.py), [CommitStorage](alignment/storage.py) and [WAL](alignment/restart.py) | Exercise an evidence request while the retained range advances            |
| §10 Initial startup                                 |     2 |    2 | [LaunchTrace](alignment/startup.py) follows the record through reopen and the first commit                              | Follow deployment and the switch from Unzen through the first signed vote |
| §10.1 Protocol upgrade                              |     3 |    3 | [Inbox schedule and ABCI](alignment/upgrade.py) and [two binaries on one home](alignment/rollout.py)                    | Cross a supported ruleset change under a mixed-version quorum             |

Use the [scenario index](TLA.md#scenario-index) for individual configurations, witness names and
runners. [ResumeChainTrace](alignment/ResumeChainTrace.tla) exercises
`FullNodeResume` directly. [JoinTrace](alignment/JoinTrace.tla) also uses
it in its second window.
The generation runner uses [RecoveredTrace](alignment/RecoveredTrace.tla) for
`RecoveryGeneration` and [GenerationTrace](alignment/GenerationTrace.tla) for a
separate staking comparison. The [CometBFT check](comet/check.py) for
`ProposerRestore` is a separate experiment with its own inputs. It supplies
the observed proposer choices used in the model. It does not replay that
configuration in both directions.

## Which revisions do these results cover?

The default [client and protocol revision](https://github.com/taikoxyz/taiko-mono/commit/7de6b358ee250178aa9e867efa6304ca6768b9a6)
uses Reth `c2c27508a3`. The five questions below use six comparisons.
The two direction columns give the number of histories and observations recorded
at that revision. The last column counts distinct altered histories rejected
within each reverse run. A returning validator can sign at different heights
on different runs.

| Question                                                                                                     | TLC to code | Code to TLC | Rejected |
| ------------------------------------------------------------------------------------------------------------ | ----------: | ----------: | -------: |
| [Which votes count after a delayed return?](TLA.md#which-votes-count-across-a-delayed-return)                |      3 / 21 |      4 / 28 |      446 |
| [How far can the block pool advance?](alignment/pruned_peer.py)                                              |      4 / 66 |    10 / 165 |    2,372 |
| [Can a full node join with one pruned peer?](TLA.md#how-does-a-join-proceed-when-one-peer-has-pruned-blocks) |      2 / 22 |      2 / 22 |      231 |
| [What survives a replacement home restart?](TLA.md#what-survives-an-interrupted-replacement)                 |      2 / 15 |      2 / 17 |      383 |
| [What ends a lander run?](TLA.md#what-happens-when-the-worker-refuses-even-one-block)                        |      2 / 22 |      2 / 22 |      286 |
| [When can replay resume?](TLA.md#can-a-missing-or-stale-blob-delay-reconstruction)                           |      2 / 20 |      2 / 20 |      291 |

To repeat these six comparisons, pass one of the following options to
each corresponding `alignment/*.py` runner.

- `--revision af50798bf4661840697f19ea0acd9d71c33a6197` changes the Reth
  dependency and the local EL image to `f15ab2f7fb`.
- `--revision 86b4da4cf9223bf231c7716ce6948a3d29b202db` keeps that image
  and disables the Rust Prometheus dependency's default features.

The Etna SPEC, Etna contracts, ABCI, launcher and lander sources match
across all three revisions. Keep the
[Raiko2 host](TLA.md#what-happens-when-the-worker-refuses-even-one-block)
fixed. The block pool uses the launcher's CometBFT dependency alone.

[The drift check](alignment/drift.py) reports changed paths between
these commits. In particular, a change to `DevnetInbox.sol` falls outside
Etna. The [two-build comparison](alignment/rollout.py) checks all
contract sources. Its recorded upgrade starts at `b91809d780` and ends at
`7de6b358ee`. Both later revisions fall outside that comparison.
The six comparisons do not exercise a staged-sync reorg in Reth.

## What to track alongside the two columns

- **Progress assumptions.** Read [Progress and Spec](Etna.tla) together. Record the trigger,
  required fairness and endpoint for each claim. A finality-dependent step can stay blocked
  while L1 stops advancing. A reachable witness alone cannot establish eventual progress.
- **Trace sensitivity.** Replay TLC inputs against the pinned implementation, then check
  independently recorded implementation observations against TLC. Mark reused schedule grids.
  Count changed observations rejected by the matcher separately from changes to model rules
  that a property catches. One does not establish the other.
- **Integration depth.** Label each run by the boundary it crosses. A mocked ABCI call,
  a socket exchange with CometBFT, a disk restart and a local multi-node run answer different
  questions. Track the exact steps observed before and after the interruption.
- **Revision and reruns.** Check [source drift](alignment/drift.py) before reusing results.
  Keep the client revision, external dependency versions and scenarios rerun together.
  Mark timeouts and skipped suites separately. The [CI workflow](../../../.github/workflows/formal-etna-tla--test.yml)
  runs the Python tests, SANY, the export checks below and two full TLC configurations.
  The entire model suite, rule changes, implementation runs and devnets require separate runs.

## Would the properties catch a changed rule?

Run the [rule checks](alignment/sensitivity.py) with the same TLC jar.
For one module, add `--module SnapshotArchiveTrace`. To check only the
baseline schedules as in CI, add `--exports-only`.

```sh
python3 alignment/sensitivity.py "$TLA2TOOLS_JAR"
```

Each baseline must complete and export the full set of schedules required
by its comparison runner. This catches a transition that becomes impossible
even when every remaining history satisfies the invariant. The runner then changes
one rule in a fresh copy, without constraining the search to observed
client histories. It requires TLC to report the named invariant violation.
A syntax error, a timeout or a different violation fails the check.

| Module               | Changes | Example                                      | Expected invariant |
| -------------------- | ------: | -------------------------------------------- | ------------------ |
| AnchorRpcTrace       |       4 | Save the new height in FinalizeBlock         | `Durable`          |
| ResumeChainTrace     |       4 | Release finality before the replay completes | `ResumeOrder`      |
| SnapshotArchiveTrace |       6 | Execute the repeated prefix again            | `ProbeOrder`       |
| CutoverTrace         |       5 | Confirm the vote without a successor         | `HistorySafe`      |
| RolloutTrace         |       5 | Apply the stop to the candidate's timestamp  | `Preserved`        |
| HandoverDelayTrace   |       4 | Charge a key outside the signing set         | `DelaySafety`      |
| PrunedPeerTrace      |       6 | Apply a block before its successor           | `Safety`           |
| PrunedJoinTrace      |       5 | Report the peer's retention floor locally    | `JoinOrder`        |
| InterruptedTrace     |       4 | Count votes before replay                    | `ResumeOrder`      |
| ProofServiceTrace    |       6 | Reuse a runner after its terminal exit       | `CapacityOrder`    |
| RemoteArchiveTrace   |       6 | Decode the stale HTTP success                | `RemoteOrder`      |

These 55 changes exercise 11 projections. They leave the Rust and
Solidity sources untouched. The reverse comparisons separately change
observations to check the history matcher.

## Which progress claims actually have work to do?

Run the normal [model checks](TLA.md#run-and-review) first. With the same tools, run

```sh
python3 check_progress.py "$TLA2TOOLS_JAR"
```

[The additional pass](check_progress.py) follows the parsed `Progress` formula through its
named conjunctions. For each `P ~> Q` it looks for a reachable state with `P` true and `Q`
still false. A configuration that only sees both true cannot supply this example.
TLC evaluates the height ranges for each configuration. The report names all configurations
that supply an example for a clause and height. It fails if any instance lacks an example
across the suite. A single example suffices even when other schedules never reach that state.

The pass also looks for a behavior in [JoinRefresh](JoinRefresh.cfg) that satisfies
`ResumeInputs` and has unfinished work after a restart. It asks TLC to refute the negation
of just that example. The original `ResumeProgress` check establishes the eventual result
under those inputs. Neither check places a time limit on recovery or requires L1 to advance
in every execution.
