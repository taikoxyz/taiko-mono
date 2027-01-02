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
| Model   | 39/39 |                     13/13 |            13/13 |
| Code    | 39/39 |                     13/13 |            13/13 |

Each row has a representative path at level 3 in both columns.
This scale has reached its ceiling. Track the remaining cases in the
last column and [the other measures](#what-to-track-alongside-the-two-columns)
separately. The scores cannot establish implementation equivalence,
coverage of untested combinations or unbounded liveness.

Use the last column to decide what to run next. For example, the
[live finality comparison](#when-live-validators-see-different-finalized-checkpoints)
crosses the consensus, app and execution boundaries with an older
finalized view. The [replacement comparison](TLA.md#what-if-the-first-landing-disappears-while-a-is-waiting)
also replaces a landing before finality. The [candidate comparison](#when-two-validators-have-enough-power)
repeats that L1 schedule on each side of the quorum threshold.
The [threshold comparison](#a-threshold-change-before-finality)
replaces the owner update that selects the voting powers two heights
after its first anchor. The [membership comparison](#two-consecutive-fallback-list-changes)
checks which pair votes if a reorg removes one or both updates.
The [offline comparison](#an-incoming-validator-misses-a-block)
then stops C while the old pair signs. The [key comparison](#a-batch-catches-up-to-the-stopped-validator)
moves the checkpoint up to or past C's saved head before C returns.
All seven preserve the finalized L1 prefix.

For forfeiture, the model checks which call takes effect when the retry
and withdrawal share the maturity block. The comparison follows the
message from the L2 Bridge through the controller to staking. L1
authorization and signal verification are assumed. A separate
[pause control](TLA.md#what-still-runs-when-staking-is-paused)
compares each history with staking paused before registration.
The [registration comparison](TLA.md#which-bond-id-survives-recovery)
restores the staking and token state at a checkpoint, including
the case where a new key receives a discarded bond ID.

The code score for reconstruction uses [HTTP retrieval and EL replay](alignment/remote_archive.py).
A fresh EL waits through a missing publication and a stale response before it
executes the suffix. The separate [snapshot comparison](alignment/snapshot_archive.py)
still uses a local database copy. Public distribution remains untested.

For voting, level 3 covers the order of relay, successor confirmation
and charging a seat during a handover with all nodes running. A fast relay
can still miss the commit. The experiment checks a single departing
key per run. It does not cover every round.

For proof availability, level 3 includes a comparison that uses
controlled worker failures and external restart. Another uses a
native worker, an admitted development identity and two successful
Inbox publications. [Worker restarts](#native-worker-restarts) cover a
larger block budget, a lost reply and recovery on either side of the
host deadline. A [lander timeout](TLA.md#what-if-the-lander-times-out-first)
also tests whether a host restart changes the work required for the
same batch. Hardware-backed proofs remain outside the comparison.

For overlapping batches, the native worker and runner race a second
account. The comparison checks the mined batch, the retained Inbox
records and the restarted validator's trust before or after L1 finality.
The rival can land before the runner rechecks the job, just before
gas estimation or after estimation but before broadcast. The last
case distinguishes a covered range from a failed call that consumes
a nonce and requires another estimate. After these runs with separate
receipts, [two senders share a block](TLA.md#can-two-landings-share-one-l1-block).
The comparison also checks which checkpoint is visible before mining.
[A separate test](TLA.md#what-if-the-pending-rival-disappears) lets the
rival stay pending through one or two refused estimates. It checks
whether the runner reuses the proof after removal and retires the job
after either sender lands. The [reference comparison](#reference-age-at-inclusion)
also lets one empty L1 block separate estimation from inclusion.
With [three accounts](#three-landers-in-two-blocks), a second landing
can change the stored parent again before the local transaction executes.
[Fee resubmission](#resubmission-with-one-runner-call) follows one
pending transaction through a retained or evicted original.

For startup, the first comparison follows the launcher's signing gate
with controlled L1 and EL responses. The second runs one EL and
one validator through a nonzero switch, first landing and restart.
The Unzen proof result and the checkpoint forwarding call are supplied
by a fixture. The L2 proxies are already in place.

For consensus history, level 3 applies to retained headers, commits and
block-pool recovery across an offline prune. It excludes evidence adjudication
and any pruning concurrent with block production.

For upgrades, level 3 applies to a binary restart in the same signing
domain. Both builds support only ruleset 0. The comparison covers a pause
or continued operation after cancellation. It cannot establish execution
under a future ruleset.

| SPEC and behavior                                   | Model | Code | Example evidence                                                                                                                             | Next gap                                                       |
| --------------------------------------------------- | ----: | ---: | -------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| §3.1–3.4 Proposal, vote and decision                |     3 |    3 | [Late prevotes](alignment/recovery_rounds.py) and [successor commits](alignment/recovery_confirm.py)                                         | Replay the second round change through the full reactor        |
| §§3.3, 9 Anchor and checkpoint trust                |     3 |    3 | [Cold finalization](alignment/anchor_rpc.py), [live validators](alignment/recovery_views.py) and [vote weight](alignment/recovery_weight.py) | Change the threshold and the key list in different L1 slots    |
| §§4.1, 4.3 Committee and fallback activation        |     3 |    3 | [New powers](alignment/recovery_threshold.py), [new keys](alignment/recovery_roster.py) and [key return](alignment/recovery_key_return.py)   | Move the target again while C catches up                       |
| §4.2 Misses, release and return                     |     3 |    3 | [MissRetry](alignment/retry.py), [seat changes](alignment/devnet.py) and [stopping at 226](alignment/charge.py)                              | Repeat with delivery delays across successive full stores      |
| §4.4 DAO forfeiture                                 |     3 |    3 | [Committee changes](alignment/forfeit.py), [delivery](alignment/withdrawal.py) and [state restoration](alignment/registration.py)            | Check L1 authorization and Bridge replay across recovery       |
| §§5.1–5.3 Payload publication and EL reconstruction |     3 |    3 | [HTTP archive and fresh EL](alignment/remote_archive.py) and [snapshot replay](alignment/snapshot_archive.py)                                | Exercise Beacon retrieval and multiple blobs per publication   |
| §§6.1, 6.3 Landing and overlapping batches          |     3 |    3 | [3 submitters](alignment/three_landers.py), [one L1 block](alignment/same_block.py) and [two L1 pools](alignment/resubmit.py)                | Follow a landing across a real L1 network                      |
| §§6.2, 6.4 Proof availability and backpressure      |     3 |    3 | [Refusals](alignment/proof_service.py), [worker](alignment/proof_success.py) and [host restarts](alignment/host_restart.py)                  | Restart with SGX and SP1 pending once the host accepts both    |
| §8 Halt, recovery authority and generation switch   |     3 |    3 | [Retirement](alignment/retired.py), [interruptions](alignment/interrupted.py) and [cutover](alignment/cutover.py)                            | Change the authority during installation                       |
| §§5.4, 9 Join, catch-up and rejoin                  |     3 |    3 | [Pruned peer](alignment/pruned_join.py), [pool gap](alignment/peer_gap.py) and [G1 return](alignment/recovery_catchup.py)                    | Observe the full reactor handoff while sources lack a body     |
| §9.1 Consensus history, WAL and app restart         |     3 |    3 | [Store and block pool](alignment/pruned_peer.py), [CommitStorage](alignment/storage.py) and [WAL](alignment/restart.py)                      | Exercise an evidence request while the retained range advances |
| §10 Initial startup                                 |     3 |    3 | [Fresh start](alignment/startup.py), [signing gate](alignment/unzen_start.py) and [first landing](alignment/live_switch.py)                  | Switch a quorum after an Unzen proof and L2 upgrade            |
| §10.1 Protocol upgrade                              |     3 |    3 | [Inbox schedule and ABCI](alignment/upgrade.py) and [two binaries on one home](alignment/rollout.py)                                         | Cross a supported ruleset change under a mixed-version quorum  |

Use the [scenario index](TLA.md#scenario-index) for individual configurations, witness names and
runners. [ResumeChainTrace](alignment/ResumeChainTrace.tla) exercises
`FullNodeResume` directly. [JoinTrace](alignment/JoinTrace.tla) also uses
it in its second window.
The generation runner uses [RecoveredTrace](alignment/RecoveredTrace.tla) for
`RecoveryGeneration` and [GenerationTrace](alignment/GenerationTrace.tla) for a
separate staking comparison. For `ProposerRestore` the [joining vote](alignment/proposer.py)
now runs in both directions. The observation stops at one verified prevote.
The [scenario index](TLA.md#scenario-index) now has a two-way comparison
for each of the 46 configurations. Each projects only selected transitions.

## Which revisions do these results cover?

The default [client and protocol revision](https://github.com/taikoxyz/taiko-mono/commit/7de6b358ee250178aa9e867efa6304ca6768b9a6)
uses Reth `c2c27508a3`.
The two direction columns give the number of histories and observations recorded
at that revision. The last column counts distinct altered histories rejected
within each reverse run. A returning validator can sign at different heights
on different runs.

### Which rules changed since the pin?

The [change from the default to `02cb586939`](https://github.com/taikoxyz/taiko-mono/compare/7de6b358ee250178aa9e867efa6304ca6768b9a6...02cb5869395ff6c5ea7b65e2642b9f3832749383)
takes `packages/protocol/docs/etna/rules/INDEX.md` from 538 to 539
binding rules. The later index also lists 36 limitations and 10 assumptions.
[Statement digests](https://github.com/taikoxyz/taiko-mono/blob/02cb5869395ff6c5ea7b65e2642b9f3832749383/packages/formal/etna/scripts/check.py#L125-L152)
changed for 19 existing rules. One rule was added. The [next comparison
through `b37ac70235`](https://github.com/taikoxyz/taiko-mono/compare/02cb5869395ff6c5ea7b65e2642b9f3832749383...b37ac70235fff34831ef2c4d5a7269c0fc69fab7)
changes the client lockfile but leaves these statements and the Etna contracts
unchanged. The table separates observations from prerequisites. A single rule
can span the app, contracts and operator actions. The 13 scores cannot measure
how much of each of the 539 rules is covered.

| Changed rules                                                              | Evidence and limits                                                                                                                                                                                                                                                                                |
| -------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `MODEL-1-2`, `CONS-3.1-11`, new `CONS-3.1-18`                              | Gas pricing, proof input size and proving work require separate measurements. The landing fixture uses a test verifier.                                                                                                                                                                            |
| `MODEL-1-3`, `RECOV-8-25`                                                  | [Bond](alignment/bond.py) and [withdrawal](alignment/withdrawal.py) repeat the same schedules with staking paused and unpaused. Their 79 and 19 observations agree per direction. The [lander](alignment/lander_reorg.py) pauses L1 proxies separately. The L2 Bridge and SignalService stay live. |
| `STAKE-4.1-13a`, `FORF-4.4-2`, `FORF-4.4-16`, `RECOV-8-34`, `RECOV-8.1-11` | [Registration](alignment/registration.py) checks which key holds a reused ID after restoration. Expiry of an authorization for the discarded registration is an input. The comparison cannot establish that the DAO waits for it.                                                                  |
| `STAKE-4.1-32`                                                             | [Signed votes](alignment/recovery_views.py) use small heights and rounds. They do not exercise the evidence bounds or the generation before the first successful `onBlockStart`.                                                                                                                   |
| `BACKP-6.4-9`, `START-10-14`                                               | The unsettled limit stays fixed. An upgrade changing the limit must also update the configuration hash and satisfy the withdrawal delay at resumption.                                                                                                                                             |
| `RECOV-8-21`, `RECOV-8.1-7`                                                | The fixtures supply recovery inputs. They do not choose a fresh full store or enumerate outstanding authorizations to change fallback keys or the stake threshold.                                                                                                                                 |
| `START-10-1`, `START-10-5d`, `START-10-11`                                 | Local deployment supplies addresses and an initial L1 height. Production ownership, CREATE2 preflight and the lower and upper bounds on that height need separate checks.                                                                                                                          |
| `STOR-B-9`, `STOR-B-13`                                                    | The [branch fixture](alignment/recovery_view_branch.rs) verifies storage proofs for landing 6 and generation 1 at both the latest and finalized headers. It compares the decoded records with the batch and recovery inputs.                                                                       |

Use [the drift check](alignment/drift.py) before transferring results.
For a contract comparison, install the frozen dependencies in a checkout
whose protocol package manifest matches the requested revision.

For the staking checks at both revisions, run these comparisons with
the same jar and the matching contract and client sources. The two
direction columns count histories and observations per revision.

| Comparison                                                  | TLC to code | Code to TLC | Rejected |
| ----------------------------------------------------------- | ----------: | ----------: | -------: |
| [Misses and release](alignment/bond.py)                     |      8 / 79 |      8 / 79 |      112 |
| [Seat competition](alignment/seat_race.py)                  |      4 / 36 |      4 / 36 |      112 |
| [Forfeiture and membership](alignment/forfeit.py)           |   8 / 1,064 |   8 / 1,064 |       80 |
| [Message and withdrawal](alignment/withdrawal.py)           |      4 / 19 |      4 / 19 |      323 |
| [Registration after restoration](alignment/registration.py) |      2 / 12 |      2 / 12 |      204 |

The pause controls repeat the bond and withdrawal schedules. The
other three rows use the ordinary staking path. A change to the DAO
waiting rule requires an additional check outside these L2 calls.

### Restarting at a generation boundary

| Question                                                                                                              | TLC to code | Code to TLC | Rejected |
| --------------------------------------------------------------------------------------------------------------------- | ----------: | ----------: | -------: |
| [What survives each disk write?](alignment/PersistenceTrace.tla)                                                      |     15 / 90 |    30 / 180 |    1,809 |
| [Does the waiting key open before CometBFT saves state?](TLA.md#can-the-launcher-restart-before-cometbft-saves-state) |      6 / 46 |     12 / 92 |      654 |

The [runner](alignment/persistence.py) repeats 15 disk inputs and three
launcher inputs across directions. The 63 runs cover 45 distinct schedules.
The Go tests use the launcher's CometBFT pin and a KVStore app on disk.
For each of the 18 launcher runs, [two child processes](alignment/testdata/launch_test.go)
open a copy of the same stores with the real `newNode` constructor.
They use a synthetic status reply and stop before consensus. These
checks add no schedules to the table. The stock histories
include nine blocked disk restarts and two blocked starts after the key
check in the independent direction. These selected inputs cannot
estimate a failure rate. The counts exclude the two experimental builds.

### Replaying an undecided height

[WalTrace](TLA.md#restoring-a-lock-across-rounds) follows two marker
conditions with 12 observations in total. The stock CometBFT test supplies
both inputs. The same two histories are checked in each direction, with
22 altered histories rejected. The [local signing service](alignment/key_retry.py)
repeats both inputs at the two later launcher revisions below. A temporary
refusal adds a pause inside FilePV. It leaves the 12 observations unchanged.

### Ten further comparisons

This table records the original runs on [three client revisions](#revisions-and-reruns).
The worker row covers modes 0 and 1 with the earlier observation format.
The [expanded comparison](#native-worker-restarts) adds two modes and a
provider call count. Its totals replace that row when rerunning the driver.

| Question                                                                                                     | TLC to code | Code to TLC | Rejected |
| ------------------------------------------------------------------------------------------------------------ | ----------: | ----------: | -------: |
| [Can one delayed vote change the signing set?](TLA.md#can-delaying-one-vote-change-the-next-signing-set)     |      2 / 92 |      2 / 92 |      366 |
| [Which signed votes reach the successor?](TLA.md#which-signed-votes-reach-the-successor)                     |      4 / 16 |      4 / 16 |      276 |
| [Who supplies a missing block?](TLA.md#what-if-every-remaining-peer-lacks-a-requested-block)                 |      4 / 80 |     8 / 160 |      752 |
| [What can the joining node sign?](TLA.md#proposer-selection-after-offline-bootstrap)                         |       2 / 5 |       2 / 5 |       44 |
| [Which home comes after retirement?](TLA.md#what-if-the-operator-waits-before-creating-a-new-home)           |      3 / 22 |      3 / 23 |      590 |
| [Who lands the result?](TLA.md#who-publishes-a-successful-worker-result)                                     |      4 / 34 |      4 / 34 |      582 |
| [Which parent survives a race?](TLA.md#which-checkpoint-survives-a-competing-landing-and-a-restart)          |      6 / 34 |      6 / 34 |      629 |
| [Who signs after Unzen?](TLA.md#which-height-does-the-first-etna-vote-sign-after-unzen)                      |      2 / 19 |      2 / 19 |      293 |
| [Can one EL cross a nonzero switch?](TLA.md#can-one-execution-client-cross-the-switch-and-the-first-landing) |      4 / 30 |      4 / 30 |      540 |
| [Which action wins at withdrawal?](TLA.md#can-a-governance-message-arrive-before-or-after-withdrawal)        |      4 / 19 |      4 / 19 |      323 |

Across the ten comparisons, TLC drives 35 histories with 351 observations.
The implementation supplies 39 separate histories with 432 observations.
The 74 runs cover 68 distinct input schedules. The matchers reject 4,395
altered histories. A history can include several processes and heights.

For overlapping batches, TLC exports seven histories for six inputs.
The first local receipt after a competing prefix selects the gas outcome.
Both directions observed a failed receipt followed by a successful retry.
The [controlled estimate](TLA.md#what-if-the-first-estimate-already-covers-the-prefix)
exercises first-attempt success separately. We have not observed that
outcome for this timing with the unmodified Anvil estimate.

For vote delivery TLC exports 12 possible histories for four inputs.
The signer mask in each successor picks the one to compare. The reverse
runs use different exiting keys. For the outage, both directions stop
a validator at 226. TLC permits two outcomes for a prompt vote and
only one for a held vote. Each network supplies 46 observations.
The implementation checks each height from 225 through 388 and
requires a successor to confirm a returning vote at 386, 387 or 388.
At least one prompt vote must count across the four networks.

For the block pool, Go chooses all eight input combinations, including
the four supplied by TLC. The proposer test repeats both choices of RPC
source independently. It compares the stock dependency and a temporary
copy with the priority change from #6227. Retirement exports
two [launcher stop outcomes](alignment/ShutdownSample.tla) for each input.
Each network runs once per input and must match one outcome in full.

### Earlier comparisons

| Question                                                                                                     | TLC to code | Code to TLC | Rejected |
| ------------------------------------------------------------------------------------------------------------ | ----------: | ----------: | -------: |
| [Which votes count after a delayed return?](TLA.md#which-votes-count-across-a-delayed-return)                |      3 / 21 |      4 / 28 |      446 |
| [How far can the block pool advance?](alignment/pruned_peer.py)                                              |      4 / 66 |    10 / 165 |    2,372 |
| [Can a full node join with one pruned peer?](TLA.md#how-does-a-join-proceed-when-one-peer-has-pruned-blocks) |      2 / 22 |      2 / 22 |      231 |
| [What survives a replacement home restart?](TLA.md#what-survives-an-interrupted-replacement)                 |      2 / 15 |      2 / 17 |      383 |
| [What ends a lander run?](TLA.md#what-happens-when-the-worker-refuses-even-one-block)                        |      2 / 22 |      2 / 22 |      286 |
| [When can replay resume?](TLA.md#can-a-missing-or-stale-blob-delay-reconstruction)                           |      2 / 20 |      2 / 20 |      291 |

### Revisions and reruns

To repeat the comparisons, pass one of the following options to
each corresponding `alignment/*.py` runner.

- `--revision af50798bf4661840697f19ea0acd9d71c33a6197` changes the Reth
  dependency and the local EL image to `f15ab2f7fb`.
- `--revision 86b4da4cf9223bf231c7716ce6948a3d29b202db` keeps that image
  and disables the Rust Prometheus dependency's default features.

The Etna SPEC, Etna contracts, ABCI, launcher and lander sources match
across all three revisions. [Controlled refusals](TLA.md#what-happens-when-the-worker-refuses-even-one-block),
[native successes](TLA.md#who-publishes-a-successful-worker-result)
and [overlapping publications](TLA.md#which-checkpoint-survives-a-competing-landing-and-a-restart)
use the same Raiko2 host at `80c329cb94`. Its lockfile pins taiko-mono at
`af50798bf4`. The block pool uses the launcher's CometBFT dependency alone.

[The drift check](alignment/drift.py) reports changed paths between
these commits. In particular, a change to `DevnetInbox.sol` falls outside
Etna. The [two-build comparison](alignment/rollout.py) checks all
contract sources. Its recorded upgrade starts at `b91809d780` and ends at
`7de6b358ee`. Both later revisions fall outside that comparison.
These comparisons do not exercise a staged-sync reorg in Reth.

### Restart comparison after the signer change

The six file-key runs of [the cold restart comparison](alignment/persistence.py)
use the three revisions above plus `74954b0e2a16c4363c6ae40aa64937b3719d5a33`,
`75399e2f88626cb248be8578d398bf4ff55af07c` and
`771b9d458cf640d634e31bc85609576b28177b1e`. All 272 independent
observations agree across revisions, including the blocked starts.
Do not extrapolate these results to other comparisons.

The [signer change at `75399e2f88`](https://github.com/taikoxyz/taiko-mono/compare/74954b0e2a16c4363c6ae40aa64937b3719d5a33...75399e2f88626cb248be8578d398bf4ff55af07c)
updates LIMIT-12-13 to allow a file or Google Cloud KMS behind FilePV.
The Etna contracts and ABCI sources still match the pin. The launcher
and dependencies changed. For a comparison at that revision, use its locked dependencies
and pass `--revision 75399e2f88626cb248be8578d398bf4ff55af07c` to
[restart](alignment/restart.py), [generation](alignment/generation.py)
and [Unzen startup](alignment/unzen_start.py). All three use file keys.

The separate [signing service comparison](TLA.md#does-replaying-a-saved-vote-still-need-the-signing-service)
defaults to `75399e2f88`. TLC supplies 7 histories with 35 observations.
The local Go service test supplies 13 with 71 observations, including all
seven TLC inputs. TLC rejects 291 altered histories. These results cover
a non-nil block at one round and a temporary refusal at one call site per
run. The server runs on loopback. No cloud service is involved.
The [subsequent update](https://github.com/taikoxyz/taiko-mono/compare/75399e2f88626cb248be8578d398bf4ff55af07c...771b9d458cf640d634e31bc85609576b28177b1e)
changes only the launcher's Go dependencies. Repeating this comparison
with `--revision 771b9d458cf640d634e31bc85609576b28177b1e` gives the
same per-event results, including request counts and saved votes.

### Client transport and paired proof tasks

[The next client revision](https://github.com/taikoxyz/taiko-mono/compare/771b9d458cf640d634e31bc85609576b28177b1e...ced0cb0a23b3c6a8549f1ea8c05b3debbb09325c)
changes ABCI transport and the lander's default set of proof tasks.
The socket comparisons use loopback TCP on both versions. The main
comparison pin stays at `7de6b358ee`. For the new client, pass
`--revision ced0cb0a23b3c6a8549f1ea8c05b3debbb09325c`.
The [publication test](alignment/publication.py) gives the same 12
histories and 25 observations on that revision and the main pin.
TLC rejects 406 changed histories on each. That test supplies one
provider reply per call.

The [paired task test](TLA.md#when-can-two-proof-tasks-release-one-batch)
defaults to `ced0cb0a23`. TLC supplies 8 histories with 34
observations. Rust supplies 7 more with 31 observations, reversing
the order in which the server releases its replies. TLC rejects 374
changed histories. A temporary failure leads to two new requests
on retry. A reverted transaction leads to a resend using the stored
pair. This comparison uses a local HTTP fixture and opaque proof bytes.
It does not establish that a worker can produce either proof.

The [collection test](TLA.md#when-can-the-lander-start-a-small-batch)
uses the same lander with two polling intervals. At `7de6b358ee`,
`ced0cb0a23` and `74deb43413`, nine TLC inputs produce 50 polls.
Rust chooses nine more inputs with 47 polls. TLC rejects 617 altered
histories per revision. A second outage after a successful wait or
landing checks that the retry delay returns to the poll interval.
In temporary copies of all three clients, removing that reset left
the original 16 histories unchanged. TLC rejected both new histories
in each copy. Keeping the deadline across a temporary status failure
and resetting it on a checkpoint change produce different poll times.

The [continuous polling test](TLA.md#when-does-the-lander-retry-on-its-own)
separates provider timeouts from the runner's retry delay. At both
`7de6b358ee` and `ced0cb0a23`, TLC supplies 4 histories with 28 polls and
Rust supplies 7 with 49 polls. TLC rejects 551 altered histories per run.
Nine inputs combine provider errors, timeouts or mined reverts with
three rival heights. Two more supply the pending estimate error and
vary whether the rival lands. The same runner reaches the third job in
all eleven cases. The sender fixture counts calls and receipts separately.

Repeating publication, paired tasks and continuous polling with
`--revision 74deb434137206e84d33181416d723d5c7a61aa3` gives the
same projected histories and control counts as `ced0cb0a23`.
The [client change](https://github.com/taikoxyz/taiko-mono/compare/8d0fdae789e77fce502531553ad29bdccc7959ec...74deb434137206e84d33181416d723d5c7a61aa3)
adds an optional TLS configuration. The lander crate tests mutual TLS
separately from these HTTP histories.

Two more comparisons use the same three client revisions. For
`7de6b358ee`, `ced0cb0a23` and `74deb43413`, pass the full revision
to each driver with `--revision`. The counts below are per revision.

- In [the local ABCI app](alignment/client.py), the five suites match
  all 303 observations from 56 TLC histories. The Rust tests supply
  34 histories with 223 observations. Those observations agree across
  the revisions. TLC rejects 135 altered histories. These runs call the
  app directly with a mock L1 and execution engine.
- For [the Inbox](alignment/check.py), [missed votes](alignment/bond.py)
  and [withdrawal](alignment/withdrawal.py), Forge matches 141 TLC histories.
  TLC accepts 37 histories from Forge and rejects 458 altered histories.
  The same results hold at `8d0fdae789e77fce502531553ad29bdccc7959ec` for
  these three contract drivers.

### Reference age at inclusion

The [reference driver](alignment/reference.py) runs against the same three
client and contract revisions. [Follow the proof](TLA.md#when-can-the-lander-reuse-a-proof-after-a-reference-ages)
to see why two transactions with the same final parent can require
different proof requests.

| Input source                     | Histories | Runner steps | Altered histories rejected by TLC |
| -------------------------------- | --------: | -----------: | --------------------------------: |
| TLC to Rust                      |        16 |           36 |                                   |
| Rust to TLC                      |        15 |           34 |                               520 |
| Controlled first estimate to TLC |         2 |            4 |                                61 |

Counts are per revision. The first two rows partition the 31 schedules.
The last row repeats the two changes of lookup path with a larger
first quote. These runs use the compiled Inbox and an EIP-2935 history
contract on Anvil. They use a mock verifier and supplied decisions.
The 12.5% increase tests a different gas outcome on these two inputs.
The model makes no claim about gas sufficiency for other batches.

### Three landers in two blocks

The [three-lander driver](alignment/three_landers.py) uses the same client
and contract revisions as the reference comparison. For each revision,
TLC selects 14 inputs with 112 observations. Rust independently selects
the other 14 with 112 observations. The reverse comparison rejects 2,408
altered histories. [Compare the three outcomes](TLA.md#which-parent-survives-two-landings-in-one-block)
when the peer reaches 4 first. Only a mined transaction spends a nonce.
One immediate checkpoint read follows the paid revert. The other paths
reconcile at a different time. The test compares Inbox records and
SignalService roots at both canonical pins, including an intermediate
landing that never appeared as a finalized tip. The fixture supplies
decisions and proof bytes. The senders and the compiled Inbox execute on a local chain.

### Resubmission with one runner call

[One landing](alignment/resubmit.py) can require several estimates and
either one or two broadcasts. [Compare the two hashes](TLA.md#does-a-fee-bump-broadcast-a-second-transaction)
with the same proof and nonce. On each of the three lander revisions,
TLC supplies 15 histories with 138 observations. Rust supplies the
other 15 with 138 observations. TLC rejects 2,517 altered histories.
Twelve schedules keep or remove the original on one node. The other
18 [split the two versions across pools](TLA.md#which-hash-wins-when-two-pools-disagree).
The transaction manager checks both hashes on the chosen node before
mining. The fixture compares the winning hash and the sender's fee
debit with the actual receipt. It supplies the decisions, proof bytes
and mining order and uses a mock verifier. The other node stays at the
common parent, so these runs stop short of testing block propagation.

[Peer import](TLA.md#what-does-the-other-pool-keep-after-import) reuses the
six split schedules without a refused fee estimate. Per revision, the
Go fixture and TLC each supply six disjoint histories with 24 observations.
TLC rejects 234 altered histories. The root `go.mod` and `go.sum` differ
between `7de6b358ee` and `ced0cb0a23`. All three revisions resolve
`taiko-geth` to `8a71a2ecb3b7` with the same module checksum.
A local geth blob pool follows the
import of a reconstructed landing block, alone or with two descendants.
The fixture checks the peer transaction before import and both
same-nonce submissions after import. The development chain has a synthetic
history and uses the lander's signed transactions and pre-landing accounts.

[Head selection](TLA.md#can-a-stored-receipt-precede-head-selection) reuses
the same twelve schedules on fresh chains. It observes each execution
before the head update. Each direction contributes 6 histories with
36 observations per revision. TLC rejects 480 altered histories, including
one premature head change for each of the 12 execution steps in the
Go-selected half.

### Replacing the latest L1 branch

These checks use one fork with a common reference. Each branch
preserves its own settlement history. The lander can move to a new
latest checkpoint while the app's finalized cut stays fixed. Start with
[the two commands](TLA.md#can-a-proof-survive-an-l1-reorg) at
[`7de6b358ee`](https://github.com/taikoxyz/taiko-mono/commit/7de6b358ee250178aa9e867efa6304ca6768b9a6).

| Comparison                                                     | TLC inputs / observations | Implementation inputs / observations | Altered histories rejected by TLC |
| -------------------------------------------------------------- | ------------------------: | -----------------------------------: | --------------------------------: |
| [Blob pool after selection](alignment/reorg.py)                |                   18 / 78 |                              18 / 78 |                               966 |
| [Proof and receipt across a switch](alignment/lander_reorg.py) |                    9 / 48 |                               9 / 48 |                               774 |
| [Snapshot across a switch](alignment/snapshot_reorg.py)        |                  72 / 144 |                             72 / 144 |                             1,038 |
| [Latest and finalized headers](alignment/final_reorg.py)       |                   10 / 36 |                              10 / 36 |                               324 |
| [Recovery and genesis](alignment/recovery_reorg.py)            |                  42 / 210 |                             42 / 210 |                             3,780 |
| [Worker and restart](alignment/recovery_node.py)               |                  84 / 588 |                             84 / 588 |                             6,468 |
| [Second L1 reader](alignment/recovery_lag.py)                  |                   24 / 72 |                              24 / 72 |                               720 |

The two directions use disjoint inputs. The driver supplies only
schedules to the implementation. For reverse replay the fixtures
choose their own schedules. Control runs below are separate from
both columns.

- [The local geth fixture](TLA.md#does-the-orphaned-blob-transaction-return)
  checks both stored branches and the pool after its head notification.
  It offers the original sidecar explicitly on an empty B. It cannot
  establish live transaction propagation or sender rebroadcast.
- [The runner](TLA.md#can-a-proof-survive-an-l1-reorg) preserves call
  counts across a branch change while the selected chain determines
  nonce and fees. Two larger first quotes add 13 observations. One
  history repeats the missing-parent result. The other covers the
  alternate gas outcome, for 19 distinct histories with 101 observations
  in total. The verifier checks a test statement. Anvil replaces a
  suffix by snapshot and restore. Six more [controls](TLA.md#can-a-proof-survive-an-l1-reorg)
  repeat both histories ending at 3 with the Inbox and SignalService
  paused. All 36 observations check both flags and the checkpoint
  roots. The six inputs already occur in the table.
- [The RPC comparison](TLA.md#can-a-successful-snapshot-be-behind-the-new-head)
  moves the head after each possible number of replies. Of the 144
  first reads, 90 lose canonicality, four lose the requested height and
  50 succeed. All second reads return the B head. Four additional
  runner controls exercise the two delayed landings, once before and
  once after reading the number. Only the latter incur a proof request.
- [The two readers](TLA.md#what-changes-when-b-becomes-final) share one
  geth chain. They compare the latest snapshot, finalized Inbox proofs
  and the node's three height and hash verdicts. The proofs also check
  the fixed record for generation zero. A delayed landing can
  change the finalized L2 checkpoint one observation after the first
  orphaned header is ruled out. A [separate ABCI pass](alignment/final_anchor.rs)
  revisits the same 20 histories and 72 observations. It checks the
  application's anchor decisions and whether a pending confirmation
  resumes with its existing retry delay. These repeats add no schedules.
- [The recovery comparison](TLA.md#can-a-recovery-disappear-before-finality)
  changes the generation on A, B, both or neither. It checks the
  finalized genesis, the latest lander view and a generation-zero job
  across selection. In 12 of 84 plans the lander stops on A, but B
  stays in generation zero. The fixture starts a new lander on B.
  Eight reach the test sender. Four wait because B has already
  landed through height 4. At 342 of 420 observations the current finalized
  list suffices. Another 54 need the state at the record's block.
  The other 24 need an earlier event. Each of those 24 also runs once
  with the event missing and again after it returns.
- [The running node](TLA.md#when-does-the-old-node-notice-a-recovery)
  uses the same 84 forks, with and without one missing header.
  Of 168 histories, 132 end with a durable halt, 24 with the app
  catching up and 12 with a match. At second 30, 48 report `Ready`.
  Six had no read failure. Of the 42 that retry at second 31, 33 halt,
  three begin catching up and six stay ready.
  Both runs of each fork end in the same phase. In six pairs
  (prefix 0, B plan 6 or 12) the halt records name different generations.
  The uninterrupted reader observes generation 1. The delayed reader
  first sees generation 2. Separate homes exercise 516 refusals
  without fatal evidence and 156 new installations.
- [Two L1 readers](TLA.md#what-if-the-l1-reader-is-behind-the-recovery-block)
  select the same fork. One reader is still behind the recovery block
  when the app reopens. All 48 histories wait twice. In 42 the original
  genesis returns to the start directory. In six the next read sees a
  newer generation. Startup refuses and a separate running app halts.

The last two rows count node schedules on existing forks. Their
1,320 observations cover the default revision and
`c1f07d3a0c1c638aad52ca936ce857081436be29`. They use the real ABCI
application with a mock execution engine and a paused clock. They
do not measure signing behavior or time to recover on a live network.

[Signing during the retry](TLA.md#what-can-filepv-sign-before-the-retry)
runs separately at the same two revisions. Each direction compares
39 histories and 634 observations per revision. TLC rejects 984 altered
histories. Two runs halt on the first released callback. After a missing
record 13 halt on callback 2. After a missing finalized number 19 halt
on callback 31. Five keep the same generation. All 34 halted homes
refuse to reopen. The [signer comparison](alignment/recovery_vote.py)
uses a local FilePV and one validator. It exercises neither remote
signing nor live fork selection.

[Three validators observing recovery](TLA.md#who-commits-when-the-validators-stop-at-different-times)
use the same two revisions. In each direction the [comparison](alignment/recovery_quorum.py)
covers the same 298 inputs and 3,568 observations per revision. TLC
rejects 9,531 altered histories. Two controls stay on G0 and commit
at all three nodes. The table counts only the 296 schedules with
G1 final before B and C process the proposal.

| Power A, B, C | Schedules | Prevote quorum at collector | Block precommit quorum at collector | At least one local commit | A signs nil and commits |
| ------------- | --------: | --------------------------: | ----------------------------------: | ------------------------: | ----------------------: |
| 1, 1, 1       |       148 |                          90 |                                  52 |                        45 |                       0 |
| 1, 2, 3       |       148 |                          94 |                                  70 |                        60 |                       4 |

In 17 schedules a collector verifies a block commit but no local
app commits. All receivers have stopped or the only remaining receiver
lacks a vote. In 105 schedules at least one app commits. All 888 old
homes refuse to reopen after their own poll.

The [L1 replacement controls](TLA.md#which-l1-child-controls-the-vote)
repeat eight schedules under both power profiles with G0 or G1 on
the discarded child. Each revision runs the 32 controls once from
Rust and once from supplied inputs. Each pass compares 96 L1 views
and 368 repeated quorum observations against two TLC exports. Four
controls select G0 and 28 select G1. These repeats add no schedules
to the table or to the reverse TLC check.

Compare [each of five alternate precommit orders](TLA.md#which-signatures-does-each-node-save-at-45)
with A, B, C for two power profiles and eight sets of live receivers.
All 80 comparisons preserve the set of nodes applying 45. With unequal
power, 24 individual stores across 20 pairs record B and C instead of
all three signers. In 12 runs different nodes save different signer
sets for the same block. The fixture reads the saved records again
after reopening both CometBFT databases on each node.

[Startup on G1](TLA.md#when-does-the-el-replace-the-old-suffix) adds
four observations to each of the 296 recovery histories. The 888 fresh
ABCI stores start at 42. Their EL databases retain 712 old tips at
44 and 176 at 45 until the first G1 FinalizeBlock. All three apps
then commit the same child within each run. These counts describe
scheduled deliveries in one G0 round and a supplied G1 decision with
mock L1 and EL data. They give no probabilities or settlement guarantees.

Three further comparisons use powers 1, 1 and 2. Each row counts one
direction at one revision. The last row counts only height 46 after
the driver has matched the complete height 45 prefix against the
fresh proposal model. Each altered history must fail the reverse check.

| Comparison                                                               | Histories | Observations | Altered histories |
| ------------------------------------------------------------------------ | --------: | -----------: | ----------------: |
| [Reuse a locked block](TLA.md#can-a-lock-survive-a-change-of-round)      |       708 |       10,540 |            31,120 |
| [Build a new proposal](TLA.md#what-if-c-never-receives-the-old-prevote)  |       222 |        3,636 |            13,002 |
| [Confirm the votes for 45](TLA.md#which-vote-does-the-successor-confirm) |        60 |          540 |             1,616 |

With the old prevote delivered to C, 688 histories select G1 and
20 retain G0. Among the 688, a separate CometBFT vote set verifies a
round-one block commit in 300. At least one worker applies the block
in 242. In the other 58 all workers have stopped by the precommit relay.
Only four of the 242 apply before G1 becomes final. A worker may
still be voting between L1 finality and its next trust poll.

Without the old prevote, four schedules yield an empty proposal,
56 leave A stopped without the parts and 162 make A validate the
new block for the first time at finalization. The [second change of round](TLA.md#which-round-does-a-commit-after-signing-again)
accounts for 86 of these 222 histories. Eight stop A during the
mixed precommit wait. Of the 78 that reach round two, 54 apply the
round-one decision at A and 24 stop A before the parts arrive.

The successor comparison keeps G0. Its blocks record A as absent in
40 cases, nil in 16 and committed in four. Only those last four clear
A's miss bit. These are bounded schedules with controlled message
order, local signers, mock L1 and EL data and one successor. They
exercise a vote selector. The full reactor, remote signing, live
reorgs and on-chain penalty accounting remain outside these runs.

To repeat the first four comparisons at the other tested revisions, use
`--revision` with one of the following commits.

- `0abed333c65957a1d5a1595976ad5a79e58ee2b0`
- `6dc3ea26801b689002cb530e8e3db5a662a18810`
- `84b841de497fb4e30806625a735ac0e602e1fa64`

The last revision clarifies the pause rules and storage keys without
changing the contracts or client.
[The drift check](alignment/drift.py) reports changes since the default
revision, including a SPEC note about validator signing and changes to
the proving adapter. All four use taiko-geth `8a71a2ecb3b7`. The Etna
Inbox, lander L1 reader and transaction sender, and ABCI finality
checks match. In `runner.rs` the change logs the reason for a resource
limit. All four runs produced the same discrete observations. Gas
measurements can differ.

The recovery comparison ran at the default revision,
`5de603ed9f3bbb186563f844145732210f05932a` and
`c1f07d3a0c1c638aad52ca936ce857081436be29`.
All three use the same recovery contract and genesis reader. The
second revision clarifies which pending governance actions can outlive
recovery. The third also asks the DAO to check the Inbox immutables
and the expected config hash in slot 252. The tests call the owner
functions directly. They cover neither the DAO queue nor those checks.

[Four CLI controls](TLA.md#does-every-lander-stop-on-the-same-fork) at
each revision replay two of the same histories. At each starting
checkpoint a process that reads A exits, while a process that misses
A stays up. Both paths reach checkpoint 4 on B. These controls add no
schedules to the table.

No Ethereum consensus client or production prover runs here. The geth
fixtures never displace a finalized block. Anvil restores a snapshot
and advances its synthetic tag before the next reader starts.

### From an old lock to the first two committee changes

The [five-block comparison](TLA.md#who-signs-after-recovery-and-the-first-landing)
continues six of the earlier G0 histories through the first G1 landing.
The default comparison uses `7de6b358ee`. Repeat it with
`--revision 3f47e6f9cdb636bf0becef1b2cab02c9f3b18f50`.
SPEC sections 3, 4.2, 4.3, 8.4 and 9 and the ABCI app logic match.
The newer staking contract requires a nonzero registrar for `setKeyAllowed`.
These schedules register directly with the registrar disabled. All stored
seat words agree across the two revisions and `f319e70cf9`. The socket
server and launcher differ between the first two revisions. The comparison
runs the server and uses local signing without the launcher.

For each revision the [driver](alignment/recovery_rollover.py) compares
210 histories in each direction. The 1,050 observations per direction
count only the new blocks, after matching the earlier history through
startup. TLC must reject 10,892 altered histories. These include 42
swaps of the signers and votes at 129 and 130 that preserve total power
and 140 histories that assign 131 to A alone as queued on G0.

| Input              | Choices | What distinguishes the outcomes                                          |
| ------------------ | ------: | ------------------------------------------------------------------------ |
| Discarded L1 child |       2 | The old child names G0 or G1. Its replacement names G1.                  |
| Old G0 heads       |       3 | No node, B and C, or all three have committed 129.                       |
| Staking history    |       5 | Stay on fallback, switch to either pair, wait one block or change pairs. |
| Reopen after       |       7 | Run continuously, reopen after InitChain or after a commit at 127–131.   |

The [staking fixture](alignment/RolloverTrace.t.sol) exports 55 snapshots
per revision from the two branches at checkpoint 126. The mock EL
serves these words. [ABCI](alignment/recovery_rollover.rs) selects the
sets. [CometBFT](comet/testdata/recovery_rollover_test.go) supplies the
votes and saves the commits. In the change from AC to BC, 130 confirms
AC's signatures and 131 confirms BC's. The controlled schedule includes
every eligible signature and only clean, coordinated restarts.

At 131 the proposer first makes an unsigned call with 127 included
on mock L1 but still awaiting finality. This call leaves all three
committed states at 130. The driver then finalizes the landing and
checks the two hashes at each node before starting the round. After
131 commits, every app retains 127 through 131. In 30 histories the apps
then reopen and authenticate the record at 127 from a fresh L1 read.
In 150 histories the apps restart earlier and authenticate 126. The
other 30 run without an app restart. The comparison assumes successful
storage and scheduled finality. It does not cover a signed
empty proposal, a crash during cleanup or confirmation of 131 by 132.

### Local finality at the first G1 settlement boundary

The [round comparison](TLA.md#who-has-to-wait-for-l1-at-131) keeps the
G0 branch where B and C committed 129. For every input, the
[driver](alignment/recovery_finality.py) checks the old prefix through
startup and the four full G1 observations through 130. It then compares
five staking histories, eight local finality masks and two trust poll
policies at 131. The same scope and client revisions apply as above.

| First round                                    | Histories | Next action                                     |
| :--------------------------------------------- | --------: | :---------------------------------------------- |
| Proposer still waiting for finality            |        40 | Reject a signed placeholder and change round.   |
| Full proposal with one of three units of power |         6 | Wait for the prevote timeout and precommit nil. |
| Full proposal with two of three units of power |        16 | Wait for the prevote timeout and precommit nil. |
| All voting power accepts the proposal          |        18 | Commit in round zero.                           |

The 62 retries give 142 round observations per direction and revision.
In eight direct decisions and 24 retries a nonvoting observer waits in
`FinalizeBlock` after the validators have committed. The comparison
separates the block store from the Comet state and the ABCI files.
TLC must reject 4,242 controls. They change each non-input field in
each round, omit a retry or present the retry as round zero. The fixture assumes reliable
delivery, scheduled finality and an unchanged canonical L1 child after
the recovery. It does not displace a finalized L1 block.

### Interrupting one peer during the first G1 settlement

The [store comparison](TLA.md#does-the-handshake-execute-131-again)
keeps the same prefixes and revisions as the local finality comparison.
In 105 histories all peers authenticate 127 before voting. These
cover five staking histories, three target peers and seven stops.
In [32 more](TLA.md#can-a-new-l1-head-release-a-replay) a nonvoting
observer sees an unfinalized L1 child replaced. Four committee histories
combine with two starting children and [four schedules](TLA.md#which-checkpoint-does-replay-pass-to-the-execution-engine)
for finality and worker reads. No finalized L1 block changes.

The [driver](alignment/recovery_store.py) checks every cut, reopen,
handshake and successor against the same prefixes. This gives 137
histories and 548 samples per direction and revision. TLC must reject
18,632 controls. Each changes a single non-input field or omits one
of the four samples.

| Action at startup                              | Histories | Real calls to the app for 131 during replay |
| :--------------------------------------------- | --------: | :------------------------------------------ |
| Replay against the app at 130                  |        77 | One `FinalizeBlock` and one `Commit`        |
| Use Comet's saved response with the app at 131 |        45 | None                                        |
| Reopen after Comet saved state 131             |        15 | None                                        |

In 60 histories the target key left the committee at 129 or 130.
Its last signature stays at 128 or 129 while the node applies 131 and 132. In 15 histories the test saves the actual pending app state before
pruning. The old file survives until the next increase of the retention
floor. During 24 replays L1 already confirms 128 when the app sends
the finalized hash for 127. In eight, an unavailable landing record
leaves the safe hash at zero. The execution engine and L1 are fixtures.
The test reopens real local stores without a machine crash or WAL recovery.

### Reading Reth tags after replay

The [execution comparison](TLA.md#what-does-a-zero-safe-hash-do-to-the-rpc-tags)
groups the 137 store histories by payload submission and explicit
forkchoice updates (FCUs). It uses the same client revisions with their
respective Alethia Reth images at `c2c27508a3` and `f15ab2f7fb`.
Each direction runs five sequences with three restart choices each.
The 15 histories give 60 observations. Each row includes two reads of
the public tags. TLC must reject 960 controls that drop one row or
change one non-input field.

| Before the stop   | During replay                     | Histories | Latest, safe and finalized after replay |
| ----------------- | --------------------------------- | --------: | --------------------------------------- |
| No payload or FCU | Payload and FCU                   |        24 | 5, 5, 1                                 |
| No payload or FCU | Payload and FCU with safe unknown |         8 | 5, 4, 1                                 |
| Payload only      | Repeat payload and send FCU       |        15 | 5, 5, 1                                 |
| Payload and FCU   | Neither                           |        60 | 5, 5, 1                                 |
| Payload and FCU   | Repeat both                       |        30 | 5, 5, 1                                 |

Here 0 represents the common checkpoint and 4 the last executed parent.
The comparison uses six new G0 blocks. One run per sequence keeps
the EL running. The [other two](TLA.md#which-states-survive-a-restart-of-the-execution-client)
restart it after the interruption or after replay. The ten restart
observations per direction also record tags and state availability
before the next request. The store comparison checks which requests G1
actually makes. For a G1 app and real EL together, see the next comparison.

### Restarting the app and execution client together

The [joint comparison](TLA.md#where-does-replay-start-when-the-app-and-el-disagree)
uses the same two client revisions and Reth images. Each direction runs
**two fresh networks of four validators**. Each network contributes
four histories across the same three stops. The native fixture chooses
its own inputs independently of TLC. The driven run assigns the four
plans to the peers in reverse order. The driver checks the network
and assignment before comparing the 112 observations in each direction.

| G1 head | Newest app files | Initial EL heads | Heights reported by ABCI |
| ------: | ---------------- | ---------------- | ------------------------ |
|       6 | 6, 5, 4, 2       | 6, 6, 6, 6       | 6, 5, 4, 2               |
|       7 | 3, 7, 6, 4       | 7, 7, 7, 7       | 3, 7, 6, 4               |
|       8 | 8, 8, 8, 8       | 8, 7, 4, 8       | 8, 7, 4, 8               |
|       8 | 8, 8, 8, 8       | 8, 7, 3, 8       | 8, 7, 8, 8               |

The columns use the driven order. The first two stops withhold 7 and
8 files across the group. The third keeps all the files and gives
two peers shorter execution histories. Only the third peer's starting
EL height differs between the two networks. At 4 it shares one state
with the app. At 3 it shares none. In that run the app waits for 8
before answering ABCI. After the handshake all four apps trust 4,
but the EL that synced from its peer still reports safe 3 and
finalized 1. The next block moves those tags to 9 and 5. At 10 all four
trust the landing at 6 and see the canonical commit for 9. TLC must
reject 1,904 histories with one row omitted or one non-input field changed.

The [bootstrap](alignment/recovery_bootstrap.rs) checks the actual
recovery transaction and replacement of G0 blocks 2–5 before entering
the model. The driver compares the creation bytecode for the Inbox,
SignalService, proxy and test verifier against the offline build.
The [process controls](alignment/recovery_nodes.rs) are added only to
an archived test harness. The experiment uses equal fallback power and
a stable L1 branch. It checks one complete peer delivery after two
observed retries. It leaves partial delivery and peer absence open.

### Rejoining while the other three validators advance

The [catch-up comparison](TLA.md#who-signed-while-a-was-catching-up)
runs four more four-validator networks per direction on each of the
same revisions. The returning validator A starts at 8 with an EL at 3.
After two observed retries the other three validators advance the
checkpoint from 4 to 5, 6, 8 or 9. The test connects A's EL to a peer
and reads the app directly before starting its Comet process.

| Release checkpoint | Network tip | A's ABCI height | Checkpoint in A's file | A's trusted checkpoint | First commit requiring A | Confirmed in |
| -----------------: | ----------: | --------------: | ---------------------: | ---------------------: | -----------------------: | -----------: |
|                  5 |           9 |               8 |                      4 |                      5 |                       10 |           11 |
|                  6 |          10 |               8 |                      4 |                      6 |                       11 |           12 |
|                  8 |          12 |               8 |                      4 |                      8 |                       13 |           14 |
|                  9 |          13 |               8 |                      4 |          Still waiting |                       14 |           15 |

The native and driven runs swap the physical validators playing A and
B. Once A has caught up, B stops. The fixture checks each recorded
commit against the successor on a continuously running peer and
compares it with A's copy when A is online. Each direction produces
36 observations in four histories. TLC rejects 648 histories with one
missing observation or one changed output.

At checkpoint 9 the [launcher starts a follower](TLA.md#when-can-a-restart-with-its-validator-key)
until the app can match the target. TLC exports five histories for
the four inputs because two timings can give different safe tags at 13. Two controlled Reth replays check both outcomes separately from
the network observations. The test uses a local L1 branch and a test
verifier. It retains A's own signing state and does not simulate a
handoff to a different machine.

### Returning across an unfinalized L1 replacement

In the [two return histories](TLA.md#who-signs-block-13-after-an-l1-reorg),
A reopens its saved app at 8 while B, C and D are at 12. The first
landing of checkpoint 9 either survives or loses its place to an empty
sibling. In the second case the same batch lands in the next block.
Launch A's CometBFT when the original L1 height becomes final.

| First landing | Latest checkpoint | Finalized checkpoint | First process | Votes for 13 in block 14 |
| ------------- | ----------------: | -------------------: | ------------- | ------------------------ |
| Retained      |                 9 |                    9 | Follower      | B, C, D                  |
| Replaced      |                 9 |                    8 | Validator     | A, C, D                  |

Each revision uses two networks in each direction with A and B
exchanged between directions. The [driver](alignment/recovery_return.py)
compares 15 observations per direction and tests 255 single changes or
omissions. The fixture resubmits the batch itself and waits for each
L1 view to settle. It covers one replacement at depth one, a stable
finalized prefix and a test verifier. It leaves automatic retries,
different RPC views and changes to finalized history open.

### When live validators see different finalized checkpoints

The [walkthrough](TLA.md#can-a-precommit-before-it-can-apply-the-block)
follows a decision at 9 while A still trusts checkpoint 4. The
[driver](alignment/recovery_views.py) crosses three choices. One or
two validators lag, A reads 5 or skips straight to 6, and A either
stays online or restarts with the decision still pending.

| Boundary           | Evidence checked outside the 20 model columns                                                                                             |
| ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------- |
| A and B lag        | A and B prevote nil in a round where C and D prevote the same block. The stopped WALs supply the signed votes.                            |
| Only A lags        | A's stored block matches C's. A's five app files and Reth hashes still match the window saved at 8.                                       |
| A reopens          | ABCI returns the saved app hash. The last WAL marker is 9. Comet reports heights 8, 9 and 8 for the app, block store and consensus state. |
| A catches up       | A replay finishes with the hash at 9. The execution tags reach 10, 10 and 6. B stops before the next landing.                             |
| The quorum changes | Block 12 confirms A, C and D signed 11. Compare the block ID and round with C's earlier decision.                                         |

Run `python3 alignment/recovery_views.py "$TLA2TOOLS_JAR" --traces`
with the default client `7de6b358ee`, then repeat with
`--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7` (Reth `9b4694e763`).
Each revision uses eight fresh networks per direction. The fixture
swaps A and B between directions and uses the same eight input
combinations. Each direction has 64 observations. For the reverse
comparison TLC must reject 1,152 histories with one observation
missing or one of its 17 non-input fields changed.

Each signer in either commit must have a matching WAL vote for the full block ID,
including the part set header. When two validators lag, a split must occur
strictly inside all four observed round intervals at height 9.
The observer derives `stalled` from the measured tip and checkpoint heights
and checks that all four consensus processes are still trying to decide 9.
Earlier comparisons at `dbe3764a74` (Reth `f15ab2f7fb`) and `02cb586939`
(Reth `9b4694e763`) checked the signed split but took this column from
the scenario phase.

These runs use four validators with equal voting power, an unsettled
limit of four, one local Anvil chain, a test verifier and real Reth
instances. Every delayed read selects a block already seen as finalized
on that chain. Progress depends on releasing the delayed reads. The
fixture checks actual votes at 9 separately because the quorum seen by
one validator can differ from the signatures included in block 10.

### Replacing a landing during a pending decision

The [walkthrough](TLA.md#what-if-the-first-landing-disappears-while-a-is-waiting)
compares one or two delayed validators, retention or replacement of
the first landing, and live execution or a restart of A. Each of the
eight runs per direction has its own four-validator network.

Run `python3 alignment/recovery_branch.py "$TLA2TOOLS_JAR" --traces`.
For the second client build add
`--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7`.
The [combined model](alignment/RecoveryBranchTrace.tla) uses one
journal. Each direction has 64 peer samples and 40 joint L1 and
peer samples. The [driver](alignment/recovery_branch.py) preserves
the peer step on either side of B's release. In the reverse direction
TLC must reject all 2,704 histories with a missing row or one altered
non-input field. These observations reuse the eight peer schedules
above. Do not add them as independent peer scenarios.

The [observer](alignment/recovery_view_branch.rs) reads the receipt
and both Inbox checkpoints at each joint sample. It checks the
generation and landing records against the L1 state root on each
side of the two-block gap. WAL checks use a round strictly inside all
four validators' observation intervals on the surviving branch.
The comparison replaces at most one unfinalized block and resubmits
the same batch. It keeps voting power, generation and the finalized
prefix fixed.

### When two validators have enough power

The [walkthrough](TLA.md#can-the-same-two-validators-decide-without-b)
compares four and five units of ready power. To reproduce it, run
`python3 alignment/recovery_weight.py "$TLA2TOOLS_JAR" --traces`.
Repeat with `--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7`.
Each direction uses four fresh networks and 24 observations. The reverse
comparison rejects 456 histories with one missing row or altered output.
Both directions use the same two stake distributions and both L1 branches.
A and B exchange physical nodes between directions.

The [model](alignment/RecoveryWeightTrace.tla) starts with the candidate
already active. The [setup](alignment/recovery_weight_setup.rs) separately
checks registration, recovery at 3, the first full store and the two-block
delay before activation. [The observer](alignment/recovery_weight.rs)
reads the actual powers at 9 and records the app and block store heights
on each delayed peer. The [vote check](alignment/recovery_views.py)
requires strictly more than two thirds of the power in both the initial
commit and the successor. The signed prevotes show whether B was needed.
The comparison holds the set fixed across each replacement and does
not cover a power change in the middle of a round.

### A threshold change before finality

The [walkthrough](TLA.md#which-block-first-votes-with-the-new-powers)
follows an L1 owner change through the anchor at 9 and the vote at 11.
Run `python3 alignment/recovery_threshold.py "$TLA2TOOLS_JAR" --traces`.
Repeat with `--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7`.
Each direction uses six fresh networks and 45 observations. The reverse
comparison changes one output or removes a row in 855 separate histories.

The [model](alignment/RecoveryThresholdTrace.tla) checks three changes
and both L1 outcomes. [L1 and app reads](alignment/recovery_threshold_l1.rs)
distinguish low stake from a forced switch. The [observer](alignment/recovery_threshold.rs)
compares the powers at three consecutive heights and records the first
decision after B stops. A reads an earlier finalized checkpoint until
the hold ends. All four keys remain the same. The test changes one
unfinalized L1 block and keeps the generation fixed.

### Two consecutive fallback list changes

The [walkthrough](TLA.md#which-two-keys-sign-block-11) keeps two
equal votes and changes the keys. Run
`python3 alignment/recovery_roster.py "$TLA2TOOLS_JAR" --traces`.
Repeat with `--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7`.
In each direction the driver collects 23 observations on three fresh
networks. It repeats all three schedules on three more networks with
C restarting twice. Both sets of observations must match exactly.
The reverse check rejects 414 single bit changes or row omissions,
865 substitutions of a different pair and 16 changes to update
membership that preserve the number of keys.

The [model](alignment/RecoveryRosterTrace.tla) replaces zero, one
or two unfinalized blocks. The [L1 observer](alignment/recovery_roster_l1.rs)
checks the canonical block and receipt for each owner write. The
[validator observer](alignment/recovery_roster.rs) compares keys at
the anchor, in the app, in the signing sets and in the commits on all
four peers. It also reads each block's actual validator updates.
The pair selected at 9 signs at 11. Its commit appears in 12.
The finalized prefix stays fixed during the replacement. The second
run reopens C after 9 and again after 10 with its own files and EL.
The driver checks both startup records separately from the model rows.
At depth two C never joins the pair at 11. The model has no startup
state here. The comparison checks the same schedule on either side of
each restart. The next comparison lets the chain advance during the stop.

### An incoming validator misses a block

Run [the offline comparison](TLA.md#what-if-c-misses-block-10) with
`python3 alignment/recovery_offline.py "$TLA2TOOLS_JAR" --traces`.
Repeat with `--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7`.
Each direction uses twelve fresh networks per revision. For each
replacement depth, return early, late, late with a shorter EL or
late after missing the block that selects the pair.
These runs give 84 observations. The reverse check rejects 2,100
omissions or changed fields, 2,565 substitutions of a different
pair and 18 substitutions of the sole prevoter. Twelve more checks
toggle the handshake replay while preserving the pre-launch response.
Giving each complete history the other eleven input pairs adds 132 checks.

The [model](alignment/RecoveryOfflineTrace.tla) reuses the membership
transitions and tracks C's newest saved state, running app, EL head
and trust target. The [observer](alignment/recovery_offline.rs)
stops C's app and CometBFT. If C is needed at 11 and is still away
when checkpoint 7 finalizes, it checks two readings on each live peer
before reopening C.
In the [shorter EL run](TLA.md#which-state-does-c-report-if-its-el-ends-at-8),
the app resumes at 8 with a file still present for 9. Both Comet
stores report 9. The [handshake log](alignment/recovery_view_replay.rs)
must show one application of 9 with the shorter EL and none with
the original EL. If [C stops at 8](TLA.md#what-if-c-never-saved-block-9),
both Comet stores end at 8. The handshake applies nothing. C must
recover the same saved app state at 9 and report its chosen pair at 11.
All three late returns match checkpoint 7 and confirm the same signers at 11.
The experiment does not establish a time bound, progress with half
of the voting power offline, or recovery after loss of signing state.

### A batch catches up to the stopped validator

Run [the key comparison](TLA.md#can-c-start-with-its-key-at-8) with
`python3 alignment/recovery_key_return.py "$TLA2TOOLS_JAR" --traces`.
Repeat with `--revision b37ac70235fff34831ef2c4d5a7269c0fc69fab7`.
Each direction uses four fresh networks per revision and collects
16 observations. The reverse check rejects 320 omissions or changed
fields, 320 substitutions of another pair, 12 changes to the sole
prevoter, eight swaps of trust or launch observations between
endpoints and 12 substitutions of the complete input pair.

The [model](alignment/RecoveryKeyReturnTrace.tla) starts from the
same stop at 8. At tip 10 the [fixture](alignment/recovery_key_return.rs)
lands one batch starting at 7. C can match checkpoint 8 before launch.
At checkpoint 9 it must follow without the key first. In both cases
C must learn the same list as its peers and help decide 11. The
comparison checks startup order, saved state and the votes for 9
and 11. The target stays fixed after the landing. The test uses a
local verifier and does not time the key change or generate a proof.

### Native worker restarts

[The native worker comparison](TLA.md#who-publishes-a-successful-worker-result)
runs with the default client `7de6b358ee` and host `80c329cb94`.
For other pairs, set both revisions explicitly.

```sh
python3 alignment/proof_success.py "$TLA2TOOLS_JAR" --raiko2-repo "$RAIKO2_REPO" --traces \
  --revision ced0cb0a23b3c6a8549f1ea8c05b3debbb09325c \
  --raiko2-revision e51744fafeca4759d9969d6d9a82ebe0cc60ee19
```

To repeat with host `141167551b`, leave the client unchanged and
pass `--raiko2-revision 141167551bf9b35a76f2afef421a6f86ba464bc0`.
This host [reuses the registered SGX client](https://github.com/taikoxyz/raiko2/blob/141167551bf9b35a76f2afef421a6f86ba464bc0/bin/raiko2/src/server/state/etna.rs#L61-L73).
The fixture uses loopback HTTP and leaves the
[optional TLS settings](https://github.com/taikoxyz/raiko2/blob/141167551bf9b35a76f2afef421a6f86ba464bc0/crates/prover/src/gaiko2/mod.rs#L73-L79)
unset. To run the fourth pair, use the same host and pass
`--revision 74deb434137206e84d33181416d723d5c7a61aa3`.
The fixture also leaves the client's `tls` field unset.

All three host lockfiles use `etna-core` from `af50798bf4`. Both newer
clients normally request two proofs. These comparisons select the
single SGX path explicitly. The [paired task comparison](#client-transport-and-paired-proof-tasks)
checks the two-request path separately.

Each row below uses the four pairs above. The direction columns give
histories / observations per pair. The last column counts altered Rust
histories that TLC rejected on the reverse pass. The first row uses
controlled worker replies. The other five run the native development
worker. To repeat a row, substitute its script in the command above.

| Schedule                                                                                                                                                 | TLC to Rust | Rust to TLC | Rejected |
| -------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------: | ----------: | -------: |
| [Worker refusal](TLA.md#what-happens-when-the-worker-refuses-even-one-block) · [proof_service.py](alignment/proof_service.py)                            |      2 / 22 |      2 / 22 |      286 |
| [Two jobs and a worker restart](TLA.md#who-publishes-a-successful-worker-result) · [proof_success.py](alignment/proof_success.py)                        |      8 / 80 |      8 / 80 |    1,456 |
| [Lander deadline and host restart](TLA.md#what-if-the-lander-times-out-first) · [host_restart.py](alignment/host_restart.py)                             |      2 / 13 |      2 / 14 |      241 |
| [Competing landing and app restart](TLA.md#which-checkpoint-survives-a-competing-landing-and-a-restart) · [overlap_trust.py](alignment/overlap_trust.py) |      6 / 34 |      6 / 34 |      629 |
| [Pending rival removed or mined](TLA.md#what-if-the-pending-rival-disappears) · [pending.py](alignment/pending.py)                                       |      2 / 16 |      2 / 16 |      327 |
| [Two senders in one block](TLA.md#can-two-landings-share-one-l1-block) · [same_block.py](alignment/same_block.py)                                        |      3 / 18 |      3 / 15 |      326 |

The 364 observations in these 46 histories agree across all four
pairs. The comparison uses the projected fields. Individual runs check
the gas estimate against the signed transaction where applicable.
Gas amounts, wall time and signatures can differ across runs.

- The host and lander stay up during a worker restart. When the response
  is lost, both retry paths retain the full batch across an intervening
  L1 block. Swapping the retry paths changes the trace even when both
  receipts stay the same.
- After the lander times out, restarting the host with an empty memory
  store requires another worker POST only if the batch is still active.
- Estimating after a pending prefix lets both transactions succeed in
  one block. A pending full batch costs the local sender no nonce.
  An earlier estimate against an empty pool needed a retry behind the
  prefix in these runs.
- If the pending full batch leaves the pool, the runner estimates again
  with the original proof. If the rival lands, the runner discards the job.
  The next poll returns `Waiting` in both cases.

An optional [controlled estimate](TLA.md#what-if-the-first-estimate-already-covers-the-prefix)
uses [estimate_margin.py](alignment/estimate_margin.py) with the same
four pairs. Per pair, Rust supplies three additional histories on
existing inputs. TLC accepts their 17 observations and rejects 329
altered histories. These runs change the first local estimate and stay
outside the totals above.

The [newer clients](#client-transport-and-paired-proof-tasks)
default to SGX and SP1. The [Etna endpoint](https://github.com/taikoxyz/raiko2/blob/141167551bf9b35a76f2afef421a6f86ba464bc0/bin/raiko2/src/server/handlers/proof_api/v4/etna.rs#L66-L68)
still accepts only SGX. These native comparisons use a development
verifier that permits the single proof. Restart during two pending
tasks needs a host that accepts both proof types.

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

Each baseline must export the full set of schedules. The input grid
alone can miss a dropped observation. For example, removing the last
RPC record leaves every scheduled reply in place but hides whether the
app reopens. Removing a paid failure can make a retry look like the
first submission.

CI checks the clean export first. It then removes each history and
each observation in turn and requires the validator to reject the
result. For a consecutive `step` or `round` column starting at zero
or one, CI also repeats each nonterminal deletion with the remaining
entries renumbered. The first round must still match the initial L1
view. Otherwise deleting the first round and renumbering the retry
would hide the original rejection in all 62 retry histories.
The 69 exports exercise 2,744 history deletions, 27,456 row deletions and
18,187 renumbered deletions. These checks reuse the same TLC output.
They cover single omissions. Client runs separately compare the full
observations in both directions.

For the local rule checks the runner changes one rule in a fresh copy
without constraining the search to observed client histories. It requires
TLC to report the named invariant violation. A syntax error, a timeout
or a different violation fails the check.

| Module                 | Changes | Example                                      | Expected invariant  |
| ---------------------- | ------: | -------------------------------------------- | ------------------- |
| AnchorRpcTrace         |       4 | Save the new height in FinalizeBlock         | `Durable`           |
| ResumeChainTrace       |       4 | Release finality before the replay completes | `ResumeOrder`       |
| SnapshotArchiveTrace   |       6 | Execute the repeated prefix again            | `ProbeOrder`        |
| RejoinTrace            |       6 | Start the signer before a successful open    | `HistorySafe`       |
| PersistenceTrace       |       7 | Commit twice on saved response replay        | `PersistenceOrder`  |
| PromotionTrace         |       7 | Treat the key signal as an immediate restart | `PromotionOrder`    |
| WalTrace               |       7 | Drop the saved precommit before enqueueing   | `RequestOrder`      |
| KeyRetryTrace          |       8 | Reuse an extension after restart             | `RetryOrder`        |
| CutoverTrace           |       6 | Confirm the vote without a successor         | `HistorySafe`       |
| RolloutTrace           |       5 | Apply the stop to the candidate's timestamp  | `Preserved`         |
| HandoverDelayTrace     |       4 | Charge a key outside the signing set         | `DelaySafety`       |
| PrunedPeerTrace        |       6 | Apply a block before its successor           | `Safety`            |
| PrunedJoinTrace        |       5 | Report the peer's retention floor locally    | `JoinOrder`         |
| InterruptedTrace       |       4 | Count votes before replay                    | `ResumeOrder`       |
| ProofServiceTrace      |       6 | Reuse a runner after its terminal exit       | `CapacityOrder`     |
| ProofPairTrace         |      10 | Classify a cancellation as a size limit      | `PairOrder`         |
| ReorgTrace             |      11 | Restore a different fee bid                  | `ReorgOrder`        |
| LanderReorgTrace       |      15 | Charge B for a transaction lost with A       | `LanderOrder`       |
| SnapshotReorgTrace     |      10 | Keep a checkpoint from an interrupted read   | `ScanOrder`         |
| FinalReorgTrace        |      10 | Confirm a delayed landing at B1              | `ViewOrder`         |
| RecoveryReorgTrace     |      18 | Reverse recovery and a same-block key update | `ForkOrder`         |
| RecoveryNodeTrace      |      14 | Delay a retry while catching up              | `NodeOrder`         |
| RecoveryLagTrace       |      10 | Refuse a home before reaching its recovery   | `LagOrder`          |
| RecoveryVoteTrace      |      14 | Confuse a nil prevote with a block prevote   | `VoteOrder`         |
| RecoveryQuorumTrace    |      24 | Save every signature after reaching quorum   | `QuorumOrder`       |
| RecoveryRoundsTrace    |      29 | Lose the lock at the change of round         | `RoundOrder`        |
| RecoveryFreshTrace     |      34 | Discard an earlier decision on a new round   | `FreshOrder`        |
| RecoveryConfirmTrace   |      18 | Substitute a later prevote for the precommit | `ConfirmOrder`      |
| RecoveryRolloverTrace  |      40 | Acknowledge Commit before pruning            | `RolloverOrder`     |
| RecoveryFinalityTrace  |      30 | Skip a mixed prevote timeout                 | `FinalityOrder`     |
| RecoveryEngineTrace    |      23 | Clear the safe tag on an unknown hash        | `EngineOrder`       |
| RecoveryJointTrace     |      20 | Promote safe during peer sync                | `JointOrder`        |
| RecoveryCatchupTrace   |      32 | Count current peers for the preceding commit | `CatchupOrder`      |
| RecoveryReturnTrace    |      22 | Retain the receipt from the replaced block   | `ReturnOrder`       |
| RecoveryViewsTrace     |      23 | Execute the saved decision before release    | `ViewsOrder`        |
| RecoveryBranchTrace    |      10 | Omit the receipt at finality                 | `BranchOrder`       |
| RecoveryWeightTrace    |      11 | Accept exactly two thirds                    | `WeightOrder`       |
| RecoveryThresholdTrace |      17 | Activate the new set one block early         | `ThresholdOrder`    |
| RecoveryRosterTrace    |      17 | Count departed keys                          | `RosterOrder`       |
| RecoveryOfflineTrace   |      29 | Count normal catch-up as handshake replay    | `OfflineOrder`      |
| RecoveryKeyReturnTrace |      17 | Match the target on EL execution alone       | `KeyOrder`          |
| RecoveryStoreTrace     |      44 | Reuse a saved response before the app save   | `StoreOrder`        |
| PeerHeadTrace          |       7 | Publish the checkpoint before head selection | `HeadOrder`         |
| PeerPoolTrace          |       8 | Remove only the mined hash                   | `PeerImportOrder`   |
| ResubmitTrace          |      19 | Always confirm the latest broadcast          | `ResubmitOrder`     |
| ThreeLanderTrace       |      19 | Emit the original parent after an overlap    | `ThreeOrder`        |
| ReferenceTrace         |      17 | Rebuild a usable job after a gas failure     | `ReferenceOrder`    |
| CollectionTrace        |      14 | Carry the wait into a new generation         | `CollectionOrder`   |
| RunnerLoopTrace        |      12 | Start the retry delay before the timeout     | `LoopOrder`         |
| RemoteArchiveTrace     |       6 | Decode the stale HTTP success                | `RemoteOrder`       |
| ChargeTrace            |       6 | Count a held vote in the successor           | `ChargeOrder`       |
| BondTrace              |       6 | Ignore the long run of misses                | `Accounting`        |
| SeatRaceTrace          |       4 | Fund a failed claim                          | `Accounting`        |
| ForfeitTrace           |       5 | Activate one block early                     | `Accounting`        |
| RegistrationTrace      |       6 | Retain the sink balance after restoration    | `RegistrationOrder` |
| DeliveryTrace          |       6 | Keep the departing key's consecutive miss    | `DeliveryOrder`     |
| ProposerTrace          |       6 | Count a rejection as a signed prevote        | `OfferOrder`        |
| PeerGapTrace           |       5 | Keep the departed peer's block               | `GapSafety`         |
| RetiredTrace           |       5 | Initialize the skipped signing domain        | `RetiredOrder`      |
| WithdrawalTrace        |       7 | Advance the execution ID on a failed retry   | `WithdrawalOrder`   |
| OverlapTrustTrace      |      15 | Lose the first failed receipt on retry       | `OverlapOrder`      |
| ProofSuccessTrace      |      13 | Reuse the expired host task                  | `SuccessOrder`      |
| HostRestartTrace       |      10 | Keep a task across an in-memory restart      | `HostOrder`         |
| SameBlockTrace         |      17 | Advance the L1 pin inside one block          | `BlockOrder`        |
| PendingTrace           |      11 | Keep an obsolete job through the next poll   | `PendingOrder`      |
| LiveSwitchTrace        |       8 | Trust the landing before finality            | `HandoffOrder`      |
| UnzenStartTrace        |       5 | Trust the first attempted slot read          | `SwitchOrder`       |

These 874 changes exercise 67 projections. The 69 baseline runs include
both replay policies for PersistenceTrace and PromotionTrace. CI checks
their TLA+ schedules and progress properties. Building and testing
the Go variants is a separate local step. The reverse comparisons separately change
observations to check the history matcher.

There are 272 additional progress checks. Of these, 42 remove weak fairness
across 40 trace modules, including both replay policies. The other 230 keep
fairness and disable one step at a time. They prevent recovery within
the host deadline, resubmission after expiry, a new worker request after
a host restart, retirement of a covered batch, estimation against the
pending pool, rechecking after a refusal, execution of the second
transaction in a block or retry after a failed receipt.
For a pending rival, four probes disable a repeated estimate, a fresh
send after removal, retirement after mining or the next idle poll.
For collection, two probes stop the runner on its first error or before
the first idle poll after landing.
Four reference probes block mining after a quote, rebuilding an expired
job, rechecking a retained proof or polling the settled chain.
For three accounts, four probes prevent the second admission, completion
of a shared block, reconciliation of a refused estimate or finalization
of the second block.
Seven resubmission probes block a fee tick, a new broadcast, mining
the second version, selecting the relayed version, tracking the first
hash, mining the original after a second send or completing the idle poll.
Three import probes stop the construction of descendants, the import of
a three-block batch or the second stale submission.
Two head selection probes stop execution after the first block or
prevent the peer from selecting the executed candidate.
Thirteen reorg probes disable execution or selection of B, the explicit
offer, runner rechecks, proof requests, the idle poll, a fresh
snapshot, finalization of the prefix or B, or the last comparison.
Three recovery probes prevent branch selection, stop after finalizing
B1 or skip the final observation. Three node probes prevent selection,
stop the worker at B2 or omit the retry at second 31. Three probes
for the lagging reader prevent installation, catch-up or the final retry.
Five signing probes omit either initial failure, stop the timer, skip
the stable retry or skip the final store read.
Six quorum probes skip prevote delivery, precommit delivery, the last
poll, G1 installation, finalization of its first block or the commit.
Six round probes interrupt timeout, round change, old or new prevote
delivery, the last poll or the G1 commit. Seven fresh proposal probes
omit the rebuild, prevotes, decision, second round change, last parts,
last poll or G1 commit.
Five successor probes stop proposal creation, assembly, relay, saving
the child or reopening the stores.
Fourteen probes stop the new generation during restore, trust recheck, proposal, prevote
completion, partial or full precommit delivery, finalization, app save,
pruning, commit, inclusion, the unsigned probe, L1 finality or the record read.
Twelve local finality probes stop proposal handling, voting, a timeout,
round change, decision, cached execution, cold waiting, release,
completion or the final record check.
Sixteen store probes stop the decision, execution, response save, app
save, pruning, commit, acknowledgement, state save, reopen, record check,
handshake, branch switch, local finality, the early landing of 128,
worker refresh or next landing.
Five execution probes stop the restart, payload submission, the forkchoice
request, the tag update or the RPC read.
Nine joint probes prevent a landing, shutdown, EL restart, app restart,
peer delivery, opening after sync, Info observation, final replay step
or completion of the third handshake.
Fourteen catch-up probes prevent the second retry, peer delivery, opening,
initial trust refresh, Comet restart, second stop, another landing,
three-vote decision, replay as a follower, matching a replayed checkpoint,
restart with the key at the tip, application of the tip, refresh after
application or progress with B offline.
Ten return probes block mining, replacement, launch, B's departure,
finality of the next landing, a trust refresh, a three-vote decision,
keyless catch-up, promotion or progress after a receipt disappears.
Sixteen live finality probes cover movement between observations,
the stalled round, a three-vote decision, local storage and WAL order,
reopening and launching A, release of either validator, replay and
the final app commit.
Six combined probes withhold replacement, resubmission, finality,
the release of B, the validators' next step or A's intermediate pin.
Six candidate probes prevent a decision, B's release, replacement,
resubmission, A's application or the write to B's block store.
Six threshold probes stop replacement, landing, A's release, the
decision at 11, block storage or application.
Six membership probes stop the second write, replacement, landing,
a new member's vote, the first decision by the new pair or its
confirmation in the successor.
Fourteen offline probes suppress C's stop, the old pair's vote, C's vote
after rejoining, observation of the wait, reopening the app, launching
CometBFT, replacing the EL, voting at 9 while C is away, replaying
the saved block at 9, executing 9 for the first time, executing
the last missing block, applying it, rejoining or recording the successor.
Eleven key return probes block the batch, the lone vote, reopening,
launch, the trust match, restart with the key, execution of 9,
application of 10, rejoining, the confirmation at 12 or the step to 13.
Each change must produce a completed temporal
counterexample for the sole expected property. A timeout or a failed
invariant cannot satisfy the check. CI runs only the unchanged exports.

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
