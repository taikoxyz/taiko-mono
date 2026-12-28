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
| Model   | 33/39 |                     13/13 |             7/13 |
| Code    | 26/39 |                     13/13 |             0/13 |

The scores use the strongest representative path in each area. For instance,
the publication row scores the producer side. It gives no assurance about
a fresh EL importing archived bytes. Keep those remaining obligations and
the revision of the last successful run visible alongside the totals.

| SPEC and behavior                                   | Model | Code | Example evidence                                                                                          | Next gap                                                                  |
| --------------------------------------------------- | ----: | ---: | --------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| §3.1–3.4 Proposal, vote and decision                |     3 |    2 | [ProposalWait and FinalizeHandover](alignment/wait_vote.py)                                               | More rounds and deliveries across a handover                              |
| §§3.3, 9 Anchor and checkpoint trust                |     3 |    2 | [Anchor and Checkpoint](alignment/client.py)                                                              | Repeat the error classification with the live L1 adapter                  |
| §§4.1, 4.3 Committee and fallback activation        |     3 |    2 | [StakeSwitch](alignment/rotation.py)                                                                      | Move the timing overlap into a live multi-node run                        |
| §4.2 Misses, release and return                     |     3 |    2 | [MissRetry](alignment/retry.py) and [seat changes](alignment/devnet.py)                                   | Repeat with delivery delays across successive full stores                 |
| §4.4 DAO forfeiture                                 |     2 |    2 | [ForfeitTrace](alignment/forfeit.py)                                                                      | Include governance delivery and the later withdrawal                      |
| §§5.1–5.3 Payload publication and EL reconstruction |     2 |    2 | [PublicationTrace](alignment/publication.py) decodes the producer's batches across retries                | Observe public reconstruction from archived bytes through EL import       |
| §§6.1, 6.3 Landing and overlapping batches          |     3 |    2 | [Settlement and RecoveryRace](alignment/check.py) and [competing landings on Anvil](alignment/overlap.py) | Follow the same landing through client trust refresh after restart        |
| §§6.2, 6.4 Proof availability and backpressure      |     2 |    2 | [SupplyTrace](alignment/supply.py) carries an ABCI prefix through lander retries and anchor adoption      | Replace simulated proving and receipts with the service and Inbox         |
| §8 Halt, recovery authority and generation switch   |     2 |    2 | [Reacquire trust](alignment/recovered.rs) and [rejoin](alignment/rejoin.py)                               | Follow shutdown, operator installation and the first vote in one history  |
| §§5.4, 9 Join, catch-up and rejoin                  |     3 |    2 | [StateSync and JoinRefresh](alignment/sync.py)                                                            | Carry a second target advance through restart and history retention       |
| §9.1 Consensus history, WAL and app restart         |     3 |    2 | [CommitStorage](alignment/storage.py) and [WalReplay](alignment/restart.py)                               | Follow retained history through an evidence request after pruning         |
| §10 Initial startup                                 |     2 |    2 | [LaunchTrace](alignment/startup.py) follows the record through reopen and the first commit                | Follow deployment and the switch from Unzen through the first signed vote |
| §10.1 Protocol upgrade                              |     2 |    2 | [UpgradeTrace](alignment/upgrade.py) follows the Inbox schedule through ABCI and a store reopen           | Resume with upgraded software and changing anchors                        |

Use the [scenario index](TLA.md#scenario-index) for individual configurations, witness names and
runners. `FullNodeResume` runs inside the second window of [JoinTrace](alignment/JoinTrace.tla).
The generation runner uses [RecoveredTrace](alignment/RecoveredTrace.tla) for
`RecoveryGeneration` and [GenerationTrace](alignment/GenerationTrace.tla) for a
separate staking comparison. The [CometBFT check](comet/check.py) for
`ProposerRestore` is a separate experiment with its own inputs. It supplies
the observed proposer choices used in the model. It does not replay that
configuration in both directions.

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
  checks the Python tests, SANY and two TLC configurations. The full model, comparison
  runners and local devnets require separate runs.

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
