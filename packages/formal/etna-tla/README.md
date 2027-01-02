# Etna state transitions

Start with one question. **At the height limit, can a proposer and a validator disagree about the same block?**

Yes. In this example both nodes have applied block 132. Their last anchored checkpoint is 128.
The test sets the unsettled block limit to four, so height 133 needs a checkpoint of at least 129.
A proposes. B checks the proposal against its own finalized L1 view.

| What each node knows                     | A prepares                | A accepts | B accepts |
| ---------------------------------------- | ------------------------- | --------- | --------- |
| Both see only checkpoint 128             | Placeholder               | No        | No        |
| L1 includes the landing for 129          | Placeholder               | No        | No        |
| Only A sees finality                     | Block with the new anchor | Yes       | No        |
| Both see finality                        | Same request as above     | Yes       | Yes       |
| Both checkpoint workers match the record | Same request again        | Yes       | Yes       |

If B sees finality first, A still prepares a placeholder. The two nodes reject it.
This [unsigned comparison](TLA.md#when-can-a-propose-again-after-catching-up)
explicitly retries the same request. It stops at 132 without signing 133.
The example tests [the bound and anchor adoption](https://github.com/taikoxyz/taiko-mono/blob/7de6b358ee250178aa9e867efa6304ca6768b9a6/packages/protocol/docs/etna/SPEC.md#L443-L454)
with a small parameter. It makes no prediction about how long a production pause lasts.

**Does a signature mean the validator has applied the block?**
[Follow one live validator](TLA.md#can-a-precommit-before-it-can-apply-the-block)
whose L1 still reports checkpoint 4. At block 9, A can prevote nil
and then precommit the block after three other validators prevote for it.
CometBFT stores block 9 while A's app and execution client stay at 8.
The other three validators can reach 10 before A finishes 9.
If A restarts here, ABCI reports 8. CometBFT replays its saved block
9 and must still wait for A's L1 view to advance.

**What if two validators lag while a landing disappears?**
[Follow the L1 branch and all four peers](TLA.md#what-if-the-first-landing-disappears-while-a-is-waiting).
The latest Inbox goes from checkpoint 5 to 6, back to 5 and then to 6.
The finalized Inbox stays at 5 until the retry settles. Letting just B
see 5 is enough for B, C and D to decide block 9.

**Can just two of the four decide block 9?**
[Change one bond](TLA.md#can-the-same-two-validators-decide-without-b).
With four of six units of voting power, C and D need B. With five of
seven they can decide while both A and B still see checkpoint 4.
All four peers are honest. A delay in reading L1 can leave too little
power to make progress.

**When does an L1 change affect a vote?**
[Follow a threshold change from L1 to block 11](TLA.md#which-block-first-votes-with-the-new-powers).
Block 9 first reads the change. Block 10 still uses the candidate.
If the new minimum exceeds the total, C and D have only half the power
at 11. If an empty sibling replaces the update before finality, the
same two validators keep five of seven units and can decide 11 alone.

**Can a reorg change both signers without changing the vote count?**
[Start with A and B](TLA.md#which-two-keys-sign-block-11).
The owner chooses A and C, then C and D in the next L1 block.
If both updates survive, C and D sign block 11. Replacing the last
block keeps A and C. Replacing both keeps A and B. Block 12 carries
the signatures for 11 in all three cases. The driver repeats each
case with C restarting after blocks 9 and 10. C must recover the
scheduled set before either of the next two landings.

**What if C misses block 10?**
[Leave C at 9](TLA.md#what-if-c-misses-block-10). A and B can still
sign 10. Finalize checkpoint 7 to let the chain reach 11. If C now
has one of the two votes, the three running peers see just one
prevote and no precommits. If both updates disappeared, A and B
can sign 11 before C returns. The difference is which keys are
active, even though the number of running nodes stays the same.

**Which list does a returning validator report?** Keep C's saved
states through 9 but give it an execution client that stops at 8.
When only the first update survives, the file at 9 selects A and C
for 11. The [reopened app](TLA.md#which-state-does-c-report-if-its-el-ends-at-8)
reports 8 and the A, B pair for 10. CometBFT has already saved its
state at 9. Its handshake replays block 9 on the app, restoring the
selection for 11. Block 12 confirms that A and C signed 11.

**Can the same `Info` height mean something else?** Stop C
[one block earlier](TLA.md#what-if-c-never-saved-block-9). The app
still reports 8. This time both Comet stores also end at 8, so the
handshake applies nothing. C learns the selection from block 9
during catch-up. Check its saved state at 9 as well as its vote at 11.

**Can C start with its key at 8?** Keep C at 8 and
[change just the end of the next batch](TLA.md#can-c-start-with-its-key-at-8).
If the finalized checkpoint is 8, C can match both hashes before
CometBFT starts. If it is 9, C first follows without the key and
restarts with it. Both runs report 8 on reopening. Both need C's
vote at 11. The launch logs distinguish them.

**Does retrying a proof let the next block through?**
In [one small example](TLA.md#what-releases-the-height-limit-after-a-proof-retry),
the prover is busy, then a transaction reverts. The lander resends the
same proof. Even after the new checkpoint lands, block 4 needs a finalized
witness and a new anchor. Block 5 can inherit that anchor.

**What if only one of the two proof tasks succeeds?**
In the [paired task comparison](TLA.md#when-can-two-proof-tasks-release-one-batch),
a temporary failure leaves the batch in memory. The next attempt
submits both tasks again. If both tasks finished and the transaction
reverted, the lander reuses both results. A competing landing halfway
through the batch leaves the original range intact in either case.

**Can a failed landing reuse the proof?** In the [L1 reference test](TLA.md#when-can-the-lander-reuse-a-proof-after-a-reference-ages),
one empty block after estimation can change how the Inbox reads the
reference hash. At age 257, a fresh estimate lets the same proof land
on retry. At age 8192, the reference has expired. The lander requests
a new proof from the latest checkpoint.

**How long can a small batch wait?** In the [collection test](TLA.md#when-can-the-lander-start-a-small-batch),
a healthy runner wakes at the 25-second deadline. A failed status call at
second 20 delays the next poll to second 40. If the checkpoint also
changed, a fresh 25-second wait starts at that poll.

**When will it retry on its own?** In the [continuous polling test](TLA.md#when-does-the-lander-retry-on-its-own),
the second job fails three times. The runner waits 10, 20 and 30 seconds
after the failures. If the provider stays silent, each five-second deadline
also counts. The fourth attempt moves from second 70 to second 85.
A refused estimate and a mined revert produce the same retry schedule.
Only the mined revert returns a receipt.

**What if the prover refuses a single block?**
In the [host comparison](TLA.md#what-happens-when-the-worker-refuses-even-one-block),
the lander exits with `Capacity`. A competitor can still move the
checkpoint. The test explicitly starts a new lander after the chain
resumes. If the competitor lands before the single-block attempt,
the same lander can continue.

**What if the worker succeeds twice?** Follow [the two jobs](TLA.md#who-publishes-a-successful-worker-result)
through the native Raiko2 worker and the Inbox. When another account has
published the same result, the runner skips a duplicate send before that
landing is final. Validators still wait for finality and a new anchor.
If the worker starts with a one-block budget, the two-block request
fails. After the operator restarts the worker with a larger budget,
the same runner retries the original batch despite an intervening
L1 block.

**Who retries when a successful reply gets lost?** Compare modes 2
and 3 in [the same trace](TLA.md#who-publishes-a-successful-worker-result).
Both keep the second batch pending at height 4. If the worker returns
in time, the host resends the same bytes. After the host deadline,
the lander calls the provider again with the same prepared batch.
Look at the last column. It stays at 2 in the first case and rises
to 3 in the second.

**What if the lander gives up first?** Compare the first two rows of
[the host restart table](TLA.md#what-if-the-lander-times-out-first).
Both runs retry the same batch. Replacing the in-memory host adds
one worker request. If another account already landed the batch,
the lander skips the second provider call in either case.

**What if the other account publishes only block 1?**
The [original proof](TLA.md#which-checkpoint-survives-a-competing-landing-and-a-restart)
still covers both blocks. The Inbox checks block 1 and saves it as the
parent of 2. What happens to the sender depends on when block 1 landed.
In one run the sender had already estimated gas. A call inside the
transaction ran out of gas. The runner checked block 1, estimated again
and landed the same proof with the next nonce. At that point the
Inbox reported 2, only 1 was final and the online apps reached 3.
They reached 4 once 2 was final and anchored.

**Can a queued transaction already look settled?** In the
[same-block comparison](TLA.md#can-two-landings-share-one-l1-block),
the pending Inbox shows 1 after the rival queues a prefix. The latest
mined hash still gives 0. Estimating now lets both senders land in
one block. If the rival queued the entire batch, the local estimate
fails and the sender spends no nonce. Compare the same race with
an earlier estimate, where a mined revert costs one nonce.

**Can finality skip a stored landing?** Three accounts publish up to
1, 3 and 4. The last two transactions share one L1 block. A reader
watching only finalized checkpoints sees 1 and then 4. In the
[three-lander comparison](TLA.md#which-parent-survives-two-landings-in-one-block),
the last proof still covers `(0, 4]`, and the record at height 4 points
to 3. Follow the stored links to recover the intermediate landing.

**Does a fee bump spend a second nonce?** Watch [one sender](TLA.md#does-a-fee-bump-broadcast-a-second-transaction)
wait for its own pending transaction. An estimate can fail while
the original remains in the pool. If the miner removes the original,
the next estimate succeeds and the sender broadcasts a new hash with
the same nonce. With [two pools](TLA.md#which-hash-wins-when-two-pools-disagree),
the original can still land after the sender broadcasts a higher bid.
Only the mined version costs a fee. [Import the winning publication](TLA.md#what-does-the-other-pool-keep-after-import)
into a local geth chain and compare the peer's committed and pending
nonces before and after the import. In [a second run](TLA.md#can-a-stored-receipt-precede-head-selection),
the peer can already read a successful receipt by block hash while
its canonical checkpoint and pool still match the parent.

**Can two branches at checkpoint 3 accept the same proof?** A proof for
`(2, 4]` can settle over `0 → 2 → 3`. A sibling with `0 → 3` has the
same block at 3 but lacks the landing at 2. [Switch branches](TLA.md#can-a-proof-survive-an-l1-reorg)
before and after estimation to see when the sender pays for a revert.
Then check [which blob returns to the pool](TLA.md#does-the-orphaned-blob-transaction-return)
and [how a consistent read can already be old](TLA.md#can-a-successful-snapshot-be-behind-the-new-head).
[Follow B from selection to finality](TLA.md#what-changes-when-b-becomes-final)
to see when the node can confirm the new landing.

**Can a recovery disappear after stopping the lander?** Yes. The lander
can see generation 1 on the latest branch while genesis still uses
generation 0 from finalized L1. If a sibling replaces that branch, an
exited lander needs a restart. [Compare the two polling times](TLA.md#does-every-lander-stop-on-the-same-fork)
to see why another process can continue on B. [Follow the same five observations](TLA.md#can-a-recovery-disappear-before-finality)
to see which fallback keys a recovery keeps when the owner changes
them again in the same L1 block.

**When will the old node stop?** A node follows finalized L1. If
one read fails after a checkpoint match, it can still report `Ready`
while a second recovery becomes final. [Compare two running workers](TLA.md#when-does-the-old-node-notice-a-recovery)
to see why they can record different generations at halt. Then
[reopen a recovered home](TLA.md#what-if-the-l1-reader-is-behind-the-recovery-block)
with an L1 reader still behind the recovery block.
[Read the last signature after exit](TLA.md#what-can-filepv-sign-before-the-retry)
to see why two runs reporting the same checkpoint can leave
different prevotes on disk.

**Can a validator commit a block after signing nil?** Yes. In the
[three-validator example](TLA.md#who-commits-when-the-validators-stop-at-different-times),
A lacks a prevote quorum and signs a nil precommit. The block
precommits that B and C sent before stopping carry 5/6 of the power.
A commits locally before its own poll discovers G1. The recovery
checkpoint on L1 stays at 42. [Reuse all three EL databases](TLA.md#when-does-the-el-replace-the-old-suffix)
to see when the first G1 child replaces the old blocks.

**What if recovery disappears before L1 finality?** [Replace the
child of block 68](TLA.md#which-l1-child-controls-the-vote). All three
validators still trust the parent. When the new child becomes final,
its generation determines what each validator sees on its next poll.

**What if A is still locked when C takes over?** Compare
[C receiving one late prevote](TLA.md#can-a-lock-survive-a-change-of-round)
with [C preparing a new proposal](TLA.md#what-if-c-never-receives-the-old-prevote).
A prevotes X in both runs. In the second run B and C can commit Y while
A still lacks the block. Delay one more vote and [A proposes X again
before committing Y](TLA.md#which-round-does-a-commit-after-signing-again).
Then [follow the deciding round into the next block](TLA.md#which-vote-does-the-successor-confirm).

**Who signs after recovery?** [Reopen all three nodes after block 128](TLA.md#who-signs-after-recovery-and-the-first-landing).
Two different committees have the same total power. Check the signatures
at 129 and 130 to see whether the restart preserved both pending changes.
Then follow the proposer at 131. It needs a newer finalized checkpoint
before it can build the block that confirms the votes at 130. In a
second run, restart after 131 to see which record restores trust once
the apps have pruned 126.

**Can two validators commit while the third node waits for L1?**
[Change who has seen finality at 131](TLA.md#who-has-to-wait-for-l1-at-131).
With two units out of three, C alone cannot decide. Once B joins C,
the observer A can have the block and both commit records on disk
while its application still reports 130.

**Does Comet run the application again after a restart?**
[Move the interruption by one write](TLA.md#does-the-handshake-execute-131-again).
Comet has saved the same block and response in both cases. With the last
app file at 130 it repeats `FinalizeBlock` and `Commit`. With that file at
131 it uses the saved response, even if it never received the Commit reply.

**Is switching to the right L1 branch enough to finish a replay?**
[Follow one observer through the switch](TLA.md#can-a-new-l1-head-release-a-replay).
It has the decided block in its block store. The app keeps waiting even
when the new L1 tip matches the block. Its own L1 must report finality
before the execution head moves.

**What if L1 already confirms 128 while the app replays 131?**
[Compare the three views](TLA.md#which-checkpoint-does-replay-pass-to-the-execution-engine).
The worker can already trust 128, still trust 126 or lack the record
for 128. All three replays pass 127 to the execution engine as finalized.
Only the last requests a zero safe hash. [Read the three RPC tags](TLA.md#what-does-a-zero-safe-hash-do-to-the-rpc-tags)
on a shorter chain to see why the previous safe block survives even
as the finalized block advances.

**Does the execution client need the parent after a restart?** It can.
[Compare two restarts](TLA.md#which-states-survive-a-restart-of-the-execution-client).
Even when the execution head has moved to 5, the newest app file may
still point to 4. The fixture reads both states before resubmitting 5
and checks the successor at 6.

**What changes when the EL is one block further behind?**
[Compare two G1 restarts at block 8](TLA.md#where-does-replay-start-when-the-app-and-el-disagree).
The app has files for 4–8. With an execution head at 4, ABCI reports 4
and CometBFT replays 5–8. With a head at 3, the app waits for its EL
to sync from a peer. In this run ABCI then reports 8. The app trusts
checkpoint 4 while the EL still reports 1 as finalized. Block 9 moves
that tag to 5.

**How do we know the returning validator actually voted?**
[Watch two quorums in succession](TLA.md#who-signed-while-a-was-catching-up).
While A waits for its EL, B, C and D commit blocks 9 and 10. Before
CometBFT restarts, A's app already trusts checkpoint 6. Let A catch
up to 10 and stop B. Block 11 still carries B's signature for 10.
Block 12 carries A's signature for 11.

**Can A vote as soon as its execution client reaches block 8?**
[Compare checkpoints 8 and 9](TLA.md#when-can-a-restart-with-its-validator-key).
Both times the app reports height 8. At checkpoint 8 the saved
history matches both hashes and the launcher starts with the key.
At 9 it starts a follower. After the app catches up and matches 9,
the launcher restarts with the key. Block 15 confirms A's vote for 14.

**Can an L1 reorg change who gets to sign block 13?**
[Keep or replace a landing before finality](TLA.md#who-signs-block-13-after-an-l1-reorg).
In both runs the latest Inbox shows checkpoint 9 when A restarts.
If the first landing survives, 9 is already final and B, C and D have
signed block 13. If it lands one block later, A can rejoin at checkpoint
8 before B stops. Block 14 then confirms votes from A, C and D for 13.
In each run the finalized L1 prefix stays intact.

**Do all three nodes save the same signatures?** [Compare six delivery
orders](TLA.md#which-signatures-does-each-node-save-at-45). Each node
commits the same block. B and C can finish with their own two votes
before they process A's precommit. A's copy includes all three.

**What if that pending transaction disappears?** In the
[pending rival comparison](TLA.md#what-if-the-pending-rival-disappears),
the local estimate fails once or twice while the entire batch is pending.
If the rival leaves the pool, the runner estimates again and spends one
nonce with the original proof. If the rival lands, the runner
retires the job without sending. One more poll checks that the runner
waits in both cases.

**Can the same two nodes actually sign and commit after the pause?**
In a [separate run](TLA.md#can-both-nodes-sign-after-the-pause), B receives A's signed
proposal only after B sees finality. They commit 133. Block 134 requires another landing.
B proposes that block with its current in-memory commit for 133. Both nodes can do this
while their checkpoint workers still report the earlier match at 128.
After Commit at 134 the stores retain only 130–134. Watch the workers
read checkpoint 130 even after the old record has been pruned.

**If A signed 133, can 134 still record a miss for A?**
Yes. B has three quarters of the voting power. It can commit 133 alone.
If A's vote arrives while B is still waiting for the next round, B can include
it in 134. If it arrives after B has signed the next proposal and prevote,
the proposal includes only B's signature for 133. In both runs B's saved
commit for 133 has only B's vote.
Compare [the delivery orders](TLA.md#whose-commit-does-134-confirm).

**Can that one vote change the next committee?**
[Stop the same validator after 226](TLA.md#can-delaying-one-vote-change-the-next-signing-set)
in two runs. If 227 omits its vote, the thirtieth miss releases the
seat just in time for the snapshot at 256. If 227 counts it, the
release comes one block later. Under these test parameters, that
one block decides whether fallback signs at 258.

**Why can two queries for the same block show different signatures?**
At tip 133, the [commit RPC](TLA.md#what-does-the-commit-rpc-return-for-133)
reports the signatures the node saved at 133. Once that node commits 134,
it reports the signatures embedded in 134. The hash of block 133 stays the same.

**What if B rebuilds consensus before proposing?**
In both runs of the [WAL comparison](TLA.md#does-rebuilding-consensus-keep-the-late-vote),
B saves only its own vote at 133, then receives A's vote during `NewHeight`.
When B reopens the state and block stores, the saved commit still has only B's vote.
Only the run that replays A's vote from the write-ahead log includes it in 134.

**Does a committed block make a fresh app ready to sign?**
In the [app restart comparison](TLA.md#does-reopening-the-app-restore-checkpoint-trust),
B still reports height 133. Its new worker first has no target, then knows about
checkpoint 129 but lacks its landing record. The launcher's `keyMustWait`
still asks B to wait. Only a successful retry makes B ready.

**Can a ready observer still fail to restart with its key?**
Yes. At the [first block after checkpoint 6](TLA.md#can-the-launcher-restart-before-cometbft-saves-state),
the app and block store can both report 7 while CometBFT's saved
consensus state is still at 0. Both key checks pass. The v0.40.1
handshake fails if the process restarts now. The launcher has already
written the key's ownership file, so its presence alone cannot tell
you that startup succeeded. If the state save finishes between the
first check and the restart, the handshake succeeds.

**What if the record comes from the wrong L1 block?**
The [checkpoint comparison](TLA.md#checkpoint-checks-and-the-height-limit) exercises two replies
to the same request. A missing record leaves the worker waiting. If the L1 adapter reports
block 67 when the worker requested 68, the app saves fatal evidence and halts.

**Why does a one-block delay matter for committee changes?**
A [forfeiture at 255](TLA.md#when-does-a-forfeiture-change-the-signing-set)
releases a seat before the full store at 256. If the transfer fails and
the call succeeds at 256, the store has already run. In the fixture the
first fallback signing height moves from 258 to 386.

**Can a governance message still succeed after a withdrawal?**
In the [L2 delivery comparison](TLA.md#can-a-governance-message-arrive-before-or-after-withdrawal)
a retry and a withdrawal share one block. The order decides what the
owner receives. A message can remain `RETRIABLE` even after the action
it carries has ceased to be executable.

**Can the same bond ID refer to a different key after recovery?**
In the [registration comparison](TLA.md#which-bond-id-survives-recovery)
the answer depends on whether the registration survives at the
restored checkpoint. The comparison assumes that an authorization
for a discarded registration has already expired.

## Walk through the evidence

1. [Etna.tla](Etna.tla) defines the shared initial states, allowed steps and temporal properties.
   [RosterLimit.cfg](RosterLimit.cfg) selects the inputs. Find `NoRosterFinal` in the model.
   It asks TLC to rule out the state where finality has advanced but the worker still lags.
   The runner expects TLC to reach that state in a separate witness run.
2. [LimitTrace.tla](alignment/LimitTrace.tla) selects histories and exposes comparable fields.
   Model heights 40–45 correspond to L2 heights 128–133 in this fixture.
   Look at `LimitSample` and compare the two finality orders.
3. [The Go driver](comet/testdata/limit_test.go) delivers the same proposal over two ABCI sockets.
   [The Rust observer](alignment/limit.rs) records what each app reads and returns.
   [The comparison](alignment/limit.py) sends inputs to the implementation, checks its observations
   and asks TLC to reproduce independently recorded implementation histories.
   The limit comparison runs the same input grid twice. Changing individual observations
   tests whether the matcher rejects incorrect histories. It adds no new schedules.

See [coverage and open work](COVERAGE.md) for the scope of the checks, the
implementation behind each scenario and the gaps that remain.

## Run locally

From this directory, use Python 3.10+, Java 17 and the [TLC 2.19 tools jar](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4).
Set `TLA2TOOLS_JAR` to the jar path. TLC needs a local port for Java RMI.

```sh
python3 check.py "$TLA2TOOLS_JAR" --modules-only
python3 check.py "$TLA2TOOLS_JAR" --scenario RosterLimit --traces
```

The first command checks the alignment modules with SANY. The second runs TLC on the model
and prints the witnesses. The normal run must finish without errors. In a witness run,
`Error: Invariant NoRosterFinal is violated.` followed by `Reached RosterFinal` means TLC found
the requested state. Omit `--scenario RosterLimit --traces` to check every configuration.

For the socket comparison, use a checkout containing [the pinned revision](https://github.com/taikoxyz/taiko-mono/commit/7de6b358ee250178aa9e867efa6304ca6768b9a6).
Prepare the [Rust dependencies](TLA.md#compare-anchor-checkpoint-and-backpressure-decisions-with-the-rust-app),
[Go toolchain and module cache](TLA.md#does-the-first-vote-stay-in-the-waiting-round) and
[Forge 1.4.2 and protocol dependencies](TLA.md#compare-settlement-and-recovery-with-solidity) first.
Use the [launcher's Go version](../../taiko-client-rs/tools/etna-comet/go.mod) or newer.
If the drift check lists changes, [check the revisions](COVERAGE.md#which-revisions-do-these-results-cover)
before interpreting a result. The socket comparison defaults to the pinned commit.
The [signing service comparison](TLA.md#does-replaying-a-saved-vote-still-need-the-signing-service)
uses the later launcher revision that introduced KMS support.

```sh
git fetch --no-tags origin main
python3 alignment/drift.py FETCH_HEAD
python3 alignment/wait_wire.py "$TLA2TOOLS_JAR" --traces --staking
```

The drift check compares committed inputs. The runners stage the selected revision in temporary
directories. Go files under `testdata` compile there with their host packages.
Look for `RosterLimit` in the output and compare `profile=1 route=4 path=2` with orders 1 and 2.

To run just the signed comparison, including the staking contract, use

```sh
python3 alignment/wait_wire.py "$TLA2TOOLS_JAR" --traces --signed-only
```

Find the first row where B has applied 133 and A still has 132.
The next row shows both at 133. The first row for 134 shows that inclusion
alone still leaves the proposer blocked.
For `profile=1 route=4 path=2`, compare schedules 3 and 4. Both show two
signed precommits at 133. Follow `seen_b` into `embedded` and `miss` at 134.
Then compare schedules 5 and 6. Event 11 shows when B receives the
delayed vote. Watch `live_b` and compare the commits in block 134.
At event 6 of height 134 only B has committed the successor. Compare
`rpc_a canonical_a` with `rpc_b canonical_b` before and after A catches up.
For schedules 7 and 8, follow `live_b` at events 11, 12 and 13. A's vote
arrives, disappears on reconstruction and returns only in schedule 8.
Schedules 9 and 10 insert events 14–16 before event 12. Follow `target_b`
and `ready_b` while `applied_b` stays at 133.

## Other review paths

| Question                                                  | Start here                                                                                      |
| --------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| How does one validator catch up after a delayed payload?  | [Vote order and local application](TLA.md#how-does-a-apply-the-two-blocks-it-missed)            |
| How does a signature reach the next block's miss bitmap?  | [LastCommit and staking](TLA.md#which-seat-does-the-client-charge-after-a-replacement)          |
| What survives a failed commit?                            | [Storage and restart](TLA.md#commit-write-failure-and-retry)                                    |
| Which keys sign the first blocks?                         | [Generation zero](TLA.md#how-does-a-new-network-reach-its-first-commit)                         |
| Does WAL replay ask for an old vote?                      | [Consensus requests and the saved reply](TLA.md#restoring-a-lock-across-rounds)                 |
| When may a joining node vote?                             | [State sync and admission](TLA.md#joining-at-a-landed-checkpoint)                               |
| Can it reject a proposal without signing?                 | [Proposer selection after bootstrap](TLA.md#proposer-selection-after-offline-bootstrap)         |
| How does a fresh EL handle overlapping publications?      | [Blob replay](TLA.md#can-a-fresh-el-replay-the-same-block-twice-by-mistake)                     |
| What happens after repeated conflicting L1 replies?       | [HTTP adapter and saved state](TLA.md#when-do-l1-replies-leave-a-persistent-halt)               |
| Can two landings overtake a restarting node?              | [Full-node replay](TLA.md#what-happens-when-two-more-checkpoints-land-during-a-restart)         |
| Can a fresh EL use a nonzero checkpoint?                  | [Snapshot and suffix](TLA.md#can-replay-start-at-an-earlier-finalized-checkpoint)               |
| Which stores survive a generation change?                 | [Validator cutover](TLA.md#from-a-running-validator-to-its-first-vote-after-recovery)           |
| Can a new CLI bypass a scheduled stop?                    | [Binary switch](TLA.md#does-changing-the-client-binary-release-a-scheduled-pause)               |
| How does a validator return across two committee changes? | [Delayed return](TLA.md#which-votes-count-across-a-delayed-return)                              |
| What if one peer has pruned part of the history?          | [Pool and full-node join](TLA.md#how-does-a-join-proceed-when-one-peer-has-pruned-blocks)       |
| What happens after a stop on the replacement home?        | [Operator recovery](TLA.md#what-survives-an-interrupted-replacement)                            |
| Can the lander retry a one-block refusal?                 | [Raiko2 and the Inbox](TLA.md#what-happens-when-the-worker-refuses-even-one-block)              |
| Can a competing prefix change the gas needed to land?     | [First receipt and retry](TLA.md#what-if-the-first-estimate-already-covers-the-prefix)          |
| What if the archive returns an older blob?                | [HTTP replay](TLA.md#can-a-missing-or-stale-blob-delay-reconstruction)                          |
| Which signed votes make it into the next block?           | [Online vote delivery](TLA.md#which-signed-votes-reach-the-successor)                           |
| Who can supply a temporarily missing block?               | [Block pool](TLA.md#what-if-every-remaining-peer-lacks-a-requested-block)                       |
| What if recovery advances before installation?            | [Retired validator](TLA.md#what-if-the-operator-waits-before-creating-a-new-home)               |
| Does a real EL replace an old preconfirmation?            | [First Etna landing](TLA.md#can-one-execution-client-cross-the-switch-and-the-first-landing)    |
| How does signing start at nonzero height?                 | [Switch from Unzen](TLA.md#which-height-does-the-first-etna-vote-sign-after-unzen)              |
| Can a forfeiture arrive after withdrawal?                 | [Message delivery and retry](TLA.md#can-a-governance-message-arrive-before-or-after-withdrawal) |
| How do landing and recovery interact?                     | [Inbox replay](TLA.md#when-landing-races-recovery)                                              |

These checks cover finite configurations and selected implementation histories. The socket example
uses stock CometBFT and the Rust app with controlled delivery and simulated L1 and execution layer
responses. See [assumptions and limits](TLA.md#assumptions-and-limits) for fairness, omitted behavior
and the separate local devnet checks.
