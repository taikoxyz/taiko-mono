# Etna design verification

Lean 4 models and proofs of the Etna design. The authorities are `SPEC.md`, `ACCEPTANCE.md`,
`ANCHORLESS.md` and `SWITCH.md` under `packages/protocol/docs/etna` at
[#22527 at `7a92e47cd`](https://github.com/taikoxyz/taiko-mono/commit/7a92e47cd3ab9a7d7937449921c0259de44eeb38).
[`current-coverage.json`](current-coverage.json) pins their bytes and the reviewed rule
evidence; [the rule coverage report](reports/current-rule-coverage.md) is generated from it.

**No end-to-end theorem for the current design exists yet.** The proofs cover decoded
transitions, their local properties, and the landing proof's committee chain over consecutive
landings. Under named premises they also cover a governance recovery that lands again and fund
safety on L1. Fund safety means that every checkpoint the Inbox holds ends a chain of certified
landings from the start, and that the L1 Bridge accepts proofs only against such checkpoints.
For an overlapping landing, the guest's cut at the current L1 checkpoint binds both the EL
and Comet hashes. The Bridge can read the new checkpoint after settlement. The L2
staking ledger's invariants hold along every run of modeled calls and block starts, but they
are not tied to the committee's supply check. Refinement to the
contracts, the client and the guests remains open.

The launch checklist uses an operating `minTotalStake` so the first usable snapshot at H
selects the candidate at H+2. The decoded committee regressions check the threshold boundary
and the origin's two fallback heights. Operator readiness, Unzen switch rehearsal, and a
real two-proof landing of the last fallback block after a halt are network acceptance tests.
See [the launch and recovery checklist](../../packages/protocol/docs/etna/ACCEPTANCE.md).

## Libraries

- `EtnaModel`: definitions, structures and transitions; no theorems.
- `EtnaProofs`: theorems about the model, each listed in
  [`manifests/design.json`](manifests/design.json) with its exact type, role and clause edges.
- `EtnaVectors`: `lake exe etna-vectors` writes the conformance vectors in
  `testdata/etna_current_conformance`: CometBFT validator state and the appendix A encodings
  (extraData, snapshot seat records, miss bitmap, fallback-key preimage, chain_id and
  minStake calls and events). The model computes every expectation. The generator checks
  each verdict against its own reading of the rule and writes nothing on a mismatch. `tests/test_encoding_vectors.py`
  recomputes the encoding vectors from the specification's text.

## Models

- [`Amsterdam`](EtnaModel/Amsterdam.lean) validates a decoded block against an execution
  replay starting at S + 1. The height and slot both equal the parent height plus one,
  including after recovery. `validated_payload` binds the signed header and ordered transaction
  bytes to the replay, with one receipt per transaction. The list sent to `newPayloadV5`
  must match both the list returned by `getPayloadV6` and the canonical encoding of the
  replay's accesses. Its hash must match the signed header. The 124,000-byte RLP block
  limit includes the header and both list prefixes. Only the hash travels in the header.
  The EL supplies the header length, transaction meters and execution results. Canonical
  EIP-7928 encoding and counting, Keccak, strict decoding and Engine API calls are adapters.

  `access_indices` places all block-start accesses at index zero and transaction i at i + 1.
  The trace adds no treasury credit or request-queue calls. Explicit accesses still count.
  The item bound is `gasLimit / 2000` across the whole block. In the [access-list tests](tests/Amsterdam.lean),
  a 42,000-gas fixture admits 21 distinct accounts and rejects 22 even when staking reverts.
  This fixture counts accounts only. It does not measure the worst-case system access list.

- [`Gas`](EtnaModel/Gas.lean) checks each transaction against both remaining budgets.
  `block_rejects_overrun` rejects the whole block if either admission check fails anywhere.
  `block_accounting` proves that header `gasUsed` is the larger total and stays within the
  block limit. It derives each cumulative receipt and `blockValue` from the charged gas.
  In [the 220-transfer case](tests/Gas.lean), the header uses 40,392,000 gas and the last
  receipt reaches 45,012,000. The next base fee uses the header value. Tests cover the
  switch from Unzen, the fixed fee for block one, rounding and both fee clamps.
  Execution and state costs share a separate 40,000,000 gas frame at block start.
  `system_call_independent` holds for fixed transaction meters. In the
  [committee tests](tests/L2StakingProtocol.lean), exceeding the budget by one gas leaves
  a stale snapshot and selects fallback at H+2. The EL supplies metering, refunds, tips and
  normal return status. Worst-case gas cost and prover capacity remain acceptance checks.
- [`L2Staking`](EtnaModel/L2Staking.lean) models immediate seat admission and exit, delayed
  withdrawal, double-sign slashing, DAO forfeiture and `setMinStake`. The deployment value
  initializes `State.minStake`. Only the DAO caller can update it. A raise releases seats
  below the new value in seat order without setting exits or changing the stored candidate.
  A decrease leaves former occupants seatless until they top up and find a vacancy.
  [Ledger regressions](tests/L2Staking.lean) cover registration and penalties at the live
  minimum, all 128 releases, opposite delivery orders and recovery from a checkpoint.
  Block start counts consecutive misses,
  deducts a penalty at each positive multiple of `missLimit`, releases seats at
  `missReleaseLimit` and stamps `snapshotHeight` on success. The first successful call of a
  generation and the first successful call in each new 128-block interval copy the live seats
  and total stake after penalties and releases. A retry after a missed boundary leaves the
  next absolute boundary unchanged. Between full stores only the stamp changes
  (STAKE-4.2-7, STAKE-4.2-7a). Regression cases cover release with
  and without a penalty, as well as a top-up that restores a seat while one is vacant and
  reverts while all seats are held. The deployment check accepts the reference minimum of
  1,000,000 TAIKO without a total-supply admission floor. Decoded vote identities distinguish
  empty hashes from present zero hashes. A block start that would record a power of 2^64 or
  more fails (STOR-B-25).
  Token calls and canonical vote encoding and verification are execution adapters.

  `runCalls` applies block starts and transactions at given heights, `runTransfers` collects
  their transfers, and `Reachable` is a run from the empty ledger. Over every reachable ledger:

  - `set_min_stake_release_iff` shows that a successful update releases an occupied seat
    exactly when the bond's effective stake is below the new minimum.
  - `reachable_min_stake` keeps the live value between `vp_unit` and the uint256 maximum
    under `Config.valid`. The snapshot power proof uses the minimum at the time of the store.
  - `reachable_seat_bijection` and `reachable_seated_eligible`: the seat lookups agree, every
    held seat is below n_max and no bond holds two seats. A seated bond is unwithdrawn, has no
    exit and holds at least minStake.
  - `reachable_keys_registered`: every bond came from an accepted registration, and the lookup
    by its ckAddr returns its own id.
  - `reachable_call_bond_step`: one call keeps every bond at its id with its key. The exit only
    moves earlier, the forfeiture flag is never reset and is set only with an exit, and a
    withdrawal is never undone and comes `withdrawalDelay` blocks or more after the exit.
  - `block_start_releases_missed`: after a block start no occupied seat's miss count reaches
    `missReleaseLimit`.
  - `reachable_snapshot_power`: under `Config.valid` every snapshot power is at least 1 and
    below 2^64.
  - `forfeited_never_seated`: a bond forfeited along calls below height 2^48 − 1 has an exit
    and never holds a seat again. At height 2^48 − 1 the exit min(no exit, height) is the
    no-exit value, and a regression reseats the forfeited bond with a top-up in that block.
  - `run_conserves_principal`: under `Config.valid` the transfers in equal the transfers out
    plus the principal of all bonds, and a withdrawn bond holds none.

  Snapshot powers are not linked to the supply check of `validMembers`, and the uint256 bound of
  `snapshotTotalStake` is not shown. Regressions run one trace through misses, release and
  reseat, count its transfers, forfeit and top up at both heights, and fail a block start on a
  power one unit too wide.

- [`Encoding`](EtnaModel/Encoding.lean) defines appendix A's big-endian integers and ABI words,
  the chainDomain preimage (ENC-A-6) and the CometBFT chain_id (ENC-A-7, ENC-A-8).
  `min_stake_encoding` checks the 36-byte call and the single topic and data word of
  `MinStakeUpdated` (ENC-A-54, ENC-A-55). The selector and topic are constants. keccak256 is
  not modeled: `ChainIdsFrom` states that a chain_id adapter, such as `Land.GuestRules.chainId`,
  applies it to the preimage. Big-endian fields round-trip (`readBE_bytesBE`,
  `bytesBE_readBE`). Every chain_id is 48 ASCII characters (`cometChainId_ascii`) that keep all
  256 digest bits (`cometChainId_injective`), and with keccak256 collision-free a chain_id
  binds its chain ids, Inbox address and generation (`cometChainId_binds_domain`,
  `chainIds_separate_generations`).
- [`PerBlockCommittee`](EtnaModel/PerBlockCommittee.lean) decodes the 29-byte header field
  and the parent LastCommit miss bitmap. It validates all 128 candidate seat records, reads
  the full snapshot height and selects either the candidate or the L1 fallback. The uint256
  maximum forces fallback independently of L2 stake. The origin's fallback signs the first two
  blocks, and block H determines the signers of H+2. It also defines the header field's
  encoding, the block-start calldata (ENC-A-10d), the fallback-key preimage (ENC-A-36a) and
  ENC-A-48's curve check, which the vectors use for the `validPoint` adapter. Decoding is
  strict and inverts encoding (`decodeExtraData_iff`), and seat s is bit s mod 8 of byte
  28 − s/8 (`encodeExtraData_missBit`). Seat records pack and decode back (`decodeSeat_pack`,
  `decodeSeat_canonical`), and a record wider than its fields makes the candidate unusable
  (`candidateMembers_wide_record`). With the fallback hash keccak256 over the preimage and
  collision-free, a fallbackKeysHash opens to one key list (`fallback_opening_unique`).
- [`PerBlockGuest`](EtnaModel/PerBlockGuest.lean) models the decoded validator openings at a
  landing's proof origin and checks the required commits at the terminal height and at
  signing-set changes. Two commits that pass that check for one signing set share signers
  holding more than a third of its voting power; fallback key power carries no guarantee of
  slashable collateral. Its proof-origin anchor supplies only the two fallback settings for
  p+2. The ordinary L1 reference header and each header in its authenticated ancestry must
  be at or above the generation's L1 origin. Ancestry authentication, including EIP-2935
  history links and the reference-header budget, is an adapter boundary, as is EL and Comet
  header authentication. The proposal policy for moving the anchor at multiples of 1,024
  is outside the model's validity checks.
  `validCommit_needs_blocking_group` proves that any commit includes positive signed power
  from each group holding at least one third of that height's power. For a waiting group,
  this only rules out a commit if none of its previous votes can count (LIMIT-12-2).
  The [handover regressions](tests/LandingSegment.lean) check the strict quorum boundary.
  A validator with one third of the power must appear in the commit. A validator waiting
  in FinalizeBlock at 42 can have no power at 43 and be required again at 44. The examples
  check committees and commits. ABCI waits and retries need the network test in ACCEPTANCE
  section 2.
- [`LandingSegment`](EtnaModel/LandingSegment.lean) models a landing's blocks (p,h]. Each block
  carries its Comet header with the last_block_id hash, the hash that opens the header, its EL
  hash, the 4.3 decision words of its post-state and an optional commit. `acceptSegment` checks
  consecutive heights and the last_block_id links, which are empty only for the generation's
  first block. It checks both validator hashes of every block against the sets from
  `boundarySets` and `decision`, and requires a commit at h and wherever the next block's signing
  set differs. In an accepted landing every block is an ancestor, through last_block_id links, of
  a block whose commit passes `validCommit` for its own set, which signs every height between.
  Consecutive accepted landings join into one, and a run of them from the origin gets the sets
  `signingSet` gives from the landed post-states. The joins rest on two stated premises: the
  validator-set hash is injective on valid sets, and the opening at a terminal block's height and
  EL hash returns its executed post-state. Regressions cover a candidate-to-fallback switch, its
  missing commit, a trigger shifted by one block and the generation's first header.
- [`L2StakingProtocol`](EtnaModel/L2StakingProtocol.lean) connects the parent staking state and
  block-start transition to validator updates. Reverted calls preserve staking state, and a
  no-code call can clear the storage of a touched empty genesis account. The committee
  decision reads the stored post-state snapshot even after a revert. A local EL execution
  fault prevents the transition. Block start decodes the 29-byte `extraData` field, rejects a
  generation other than the chain's and passes the decoded generation and miss bitmap to the
  staking call. The Inbox slice holds the checkpoint height c, which the start write sets to S
  with S's EL hash and landing record, and which only `land` advances.
  A recovery must name the current generation, c and nonce, and starts the next generation at c.
  The start and recovery write the fallback hash and maximum anchor age into the generation
  origin. Freshness and post-start schedule lookups use the recorded age. The model covers
  the U range of 1 to 262,144 blocks, the target of 151,200 and the withdrawal delay.
  The [block-start tests](tests/L2StakingProtocol.lean) compare a seat release between stores
  with the same release at a boundary. Only the latter changes the stored total immediately.
  With unchanged candidate voting power, the regressions check
  consecutive heights signed by the candidate and a switch back from fallback. Recovery regressions
  cover the first staking call applying, reverting or finding no code. A new occupant starts
  with zero misses even when it takes the seat before the first call that applies.
  The fallback regression tracks misses across both switches. The first fallback block uses
  its candidate-signed parent, and the first block back on the candidate still uses its
  fallback-signed parent. Processing the zero bit resets the count only when the call applies.
- [`Handover`](EtnaModel/Handover.lean) checks the DAO procedure in RECOV-8-20a and RECOV-8-21.
  Both checks require a finalized execution or permanent invalidation for every message
  on every route. No `forfeit` or `setMinStake` authorization may allow another dispatch.
  The latest full store must strictly follow the generation's origin, every forfeiture and
  every seat-releasing `setMinStake`. A store precedes its block's transactions.
  Before scheduling and again before execution the DAO checks the stored candidate and the
  projection that `buildSnapshot` computes from the same block's live seats. Each set requires
  more than two thirds of its power ready and less than one third under each party's control.
  [`powerChecks_minimum_controllers`](EtnaProofs/Handover.lean) proves that at least four
  distinct parties are necessary even if each controls several keys. `handover_checks` proves
  these requirements at both stages. The adapter supplies committed staking state, complete
  authorization history on all routes, readiness and common control. Missing observations fail.
  The contract does not enforce this policy.

  `issue_requires_clear` prevents a second minimum update while an earlier one is outstanding.
  For raises and forfeitures, the DAO checks each batch before authorization, dispatch
  and retry. The adapter groups decoded calls by atomic delivery. Starting from the latest
  committed state, `projections` applies the calls in each batch in order.
  `Request.projectedStores` exposes the total seated stake in base units and each key's
  rounded voting power after each delivery.
  [`delivery_prefix_power`](EtnaProofs/Handover.lean) proves that an approved raise or forfeiture
  passes both power checks with at least four controllers after any nonempty prefix of
  any ordering of the proposed and unresolved batches, unless both forced fallback
  conditions hold. It preserves the order within each batch. The model assumes complete
  inputs and projects successful seat changes. It can include orders a route would exclude.
  Enumerating every order has factorial cost in the number of independent batches.
  [`raise_execution_power`](EtnaProofs/Handover.lean) connects this check to a successful
  staking call on the same state. Outside the fallback exception, the remaining seats meet
  both power bounds with at least four distinct controllers. The result depends on the
  staking state and the verified readiness and control observations staying current.
  Once scheduling succeeds, the DAO withholds new authorizations and sends neither kind of message.
  A failed second check leaves this freeze in place. `freeze_until_commit_or_abandon` proves
  that reaching idle requires a candidate commit or all three confirmations for abandonment.
  To abandon, the DAO rules out all pending reductions, confirms the maximum threshold
  is in effect and verifies that fallback keys are signing.
  The model takes these confirmations as inputs. Under COMM-4.3-19, the threshold in
  block J first affects signers at J + 2. In the [abandonment example](tests/Handover.lean),
  fallback signs J and its anchor proves the maximum, yet J − 1 already selected a candidate
  for J + 1. Check that selection before treating fallback signing as restored.
  [Handover tests](tests/Handover.lean) cover both equalities, changes between checks, and
  seats released on opposite sides of a full store. A top-up can restore a seat while the
  candidate still falls short of the threshold. [Recovery tests](tests/Accountability.lean)
  compare two restarts that discard a slash above the checkpoint. Only the bond without a
  prior forfeiture can be forfeited on the new chain.

- [`NodeRun`](EtnaModel/NodeRun.lean) models a node's run of one generation: the CometBFT genesis
  at the origin o, whose sets for o + 1 and o + 2 are the origin's fallback keys at power 1, then
  for each block H its block start on the parent's post-state and the update list
  FinalizeBlock(H) returns, `changesFor` from the set for H + 1 to the 4.3 target. A stated
  premise says the adapter's key labels and addresses are injective on valid keys and fit
  CometBFT's widths; address injectivity is cryptographic, like the set hash's. Under it, stock
  CometBFT accepts every target that passes `validMembers`, and the set that signs each height
  the run reaches holds exactly the keys and powers `signingSet` gives over the run's own
  post-states. The node and guest agree under a second premise, execution equivalence: each
  landed block carries the decision words of the node's post-state at its height. Then at every
  landed height the set the guest checks is the node's 4.3 set, and the node signed that height
  with a CometBFT set of exactly its keys and powers. Regressions run six blocks that switch to
  the fallback key set and back, and build an accepted landing from the node's blocks. CometBFT
  halts on a repeated key, a zero power or a sum above MAX and accepts 129 members; 4.3's
  valid-set check rejects all four. EL execution of transactions, the ABCI transport, consensus
  and the hand-over at a recovery are outside the model.
- [`Land`](EtnaModel/Land.lean) adds the L1 `land` transition. The Inbox slice gains c's EL
  hash, the slot 285 landing records and the SignalService
  checkpoints. `land` makes the reference Solidity's checks in order, all before any write:
  range and origin record, leaves, reference block and blobs, then one verifier call on
  the statement hash. The update commits only if the SignalService write succeeds.
  `land_checkpoint_write_reverts` proves that a zero state root or a failed write leaves the
  entire pre-call state in place. Hashing, the statement encoding, the verifier and the
  SignalService write permission are adapters. `Step` is one modeled Inbox call after the start
  write, and `Reachable` is the start write at S with the
  start's hash followed by any sequence of steps. From every reachable Inbox state, the owner's
  `recoverWithFallback` succeeds while the generation, the nonce and R's words fit, and so does
  `setFallbackKeys` with valid keys followed by `recover`. Either writes the next origin at c
  with the fallback key hash the Inbox then holds. After either path the landing (c, c + 1] is
  accepted and moves c to c + 1; the proof builds that one-block segment and does not assume
  that `land` succeeds. Each premise is a named definition whose docstring says who discharges
  it:

  - `ProofComplete` (MODEL-1-1, MODEL-1-2): every certified statement has a proof that both
    verifiers accept. The guests, the provers and the pinned verifier discharge it.
  - `LandedHashNonzero`: no verified statement ends at EL hash 0. `land` does not check this,
    and step 2 rejects an origin record with EL hash 0, so one such landing would block every
    later generation. `VerifierSound` with keccak256 preimage resistance discharges it.
  - `VerifierSound`: a statement both proofs verify is certified, meaning `acceptSegment` accepts
    a segment from p's record to (h, lastBlockHash, lastCometHash) under the origin record the
    reference block holds, and its execution is valid. The soundness of both proof systems and
    their guests discharges it. The fund-safety theorems in `Funds` use it.
  - `FallbackSigns`: more than 2/3 of the origin's fallback keys sign c + 1. The holders of
    those keys, running stock CometBFT from the generation's genesis, discharge it.
  - `ExecutionLive`: a valid block c + 1 exists under the new origin.
    The L2 execution layer and proposers discharge it.
  - `L1Live`: the reference block is past, readable and holds the origin record, the transaction
    carries 1 to 6 blobs, and the SignalService write is permitted. L1 and the lander discharge it.

  No premise is about the old generation's staking state, validator set or pending updates.
  After `recoverWithFallback`, while the landed anchors prove the sentinel, the guest and the
  node use the fallback key set at every landed height of the new generation, whatever L2
  staking state c holds. Regressions reject each failing check and accept a valid landing, and a
  fixture whose snapshot a captured committee holds recovers and then lands c + 1 with a
  fallback commit. Reentrancy, events, voided landing records and the `rules` word of `recover`
  are outside the model.

- [`SignalService`](EtnaModel/SignalService.lean) models the shared read path with a decoded
  root resolver and Merkle verifier. Both entry points require a proof, bind it to the
  resolved root and write no received-signal cache. Regressions exercise checkpoint
  precedence and the L2 beacon-root fallback.
- [`Bridge`](EtnaModel/Bridge.lean) puts the L1 Bridge on that read path. `processMessage`
  verifies and consumes a signal in one call, and a retry of a `RETRIABLE` message takes no
  proof. Each call runs under the SignalService's root resolution at that moment. Over every
  call sequence, a message left `RETRIABLE` or `DONE` was verified against the resolution of the
  call that processed it, so voiding a checkpoint later does not revoke it.
- [`Funds`](EtnaModel/Funds.lean) states fund safety (H1', section 1 "Funds") and the
  checkpoint half of "Finality". `CertifiedChain` is a chain of certified landings from a root
  record. Each link is a `CertifiedLanding`, which is what `VerifierSound` concludes: a segment
  that the guest accepts from the link's proof-origin record, with valid execution to the
  terminal block. `Run` runs the Inbox and the L1 Bridge together. The SignalService that the
  Bridge reads holds exactly the checkpoints that the Inbox saved. Three theorems hold:

  - `reachable_checkpoints_certified`: in every reachable Inbox state, every retained slot 285
    record ends a chain of certified landings from the start write's record at S. So does every
    saved SignalService checkpoint, with its landing's height, EL hash and state root. A
    recovery generation's first landing starts at the record retained at c, so a recovery adds
    no root.
  - `checkpoints_only_grow`: from every reachable state, each modeled call keeps or raises c.
    It leaves the record at every height at or below c as it was, and it keeps every saved
    checkpoint readable with the same values.
  - `consumed_message_proven_against_certified_checkpoint`: in a joint run with
    `usesBeaconRoots` false, consider a message that the Bridge leaves `RETRIABLE` or `DONE`.
    It was processed with a proof whose Merkle check passes against the state root of a
    certified checkpoint that the Inbox still holds. The proof composes
    `consumed_message_was_verified` with the custody theorem.

  `land_reuses_proof_at_cut` shows that an initially accepted input, leaf vector, blob list
  and proof can be used unchanged at a competing frontier c with p < c < h. It requires the
  authenticated origin, generation, reference and transaction data to remain valid and the
  actual frontier checks to pass. `overlap_settles_suffix` proves in the joint Inbox
  and Bridge run that the guest cut at c matches both hashes of the stored record. The first
  new header links to that Comet hash. Only (c,h] extends the stored frontier. The Bridge can
  read the new state root, and earlier records and roots remain available. This uses
  `VerifierSound`, the width of each guest hash and transaction-local binding of the cut and
  its leaves.

  The premises are few, and none is about consensus. No theorem assumes an honest majority, a
  signer count or stake, so each holds whatever the committee or the fallback key set signs:

  - `VerifierSound`: the soundness of both proof systems, their guests and the statement
    encoding discharges it.
  - The start write: `Reachable` and `Run` are indexed by its S and hash, which are the root of
    every chain. On a new network the DAO's initialization writes the genesis hash
    (START-10-5). On a switching network `setOrigin` takes the Unzen Inbox's last finalized
    hash at the height that the multisig names (LAND-6.1-8a). The Unzen proofs authenticate
    that hash.
  - `usesBeaconRoots = false` (Bridge theorem only): the L1 SignalService's configuration
    (START-10-5).

  The modeled calls include no upgrade. The single exception to "Finality" in the
  specification is the settlement rollback that a DAO upgrade executes after verifier failure
  (RECOV-8-27), so it is outside these theorems. The start's own SignalService checkpoint and
  the Unzen checkpoints at or below S are not in the modeled store. Regressions land twice from
  S, recover between two landings, and process one Bridge message against a saved checkpoint.
  They also reject a message whose root is no saved checkpoint, and they show every premise
  satisfiable on one fixture.

- [`Accountability`](EtnaModel/Accountability.lean) states accountable finality (H2', section 1
  "Finality" and "Slashing scope"). Who answers for a conflict depends on who signs:

  - `same_round_double_sign`: two commits that pass `validCommit` for one member list at one
    height and round, for different block ids, share signers with more than a third of the
    power. Each common signer has two counted precommits that form STAKE-4.1-32's vote pair.
  - `conflicting_landings_implicate_third`: two runs of accepted landings from the generation
    origin that land different blocks at one height agree on the signing set at the lowest such
    height. The commits that cover the two blocks there share signers with more than a third of
    that set's power. When those commits share height and round, each common signer double
    signed in one round. Otherwise the case is cross-height or cross-round: the signers are
    attributable, but STAKE-4.1-32 does not slash them. The corollary `accepted_landings_agree`
    adds Byzantine power below a third in every signing set and honest members that never
    precommit two blocks that conflict at one height, and concludes that the runs never conflict.
  - `candidate_double_sign_slashable` traces a member chosen at d to its seated bond at the
    last full store F. The call history through d must have nondecreasing heights. The stored
    power is floor(effStake / vp_unit) at F, even if the bond has since left its seat.
    Since d < F + 128, the member can sign at d + 2 no later than exit + 129. Its bond stays
    unwithdrawn before d + 2 + U + EW. A valid same-round double-sign report in this window
    takes all remaining principal. The proof uses `withdrawalDelay ≥ U + 129 + EW` from
    `Config.valid`. Under back-pressure, every height at or above d + 2 + U has a checkpoint at or
    above d + 2. `double_sign_reported` carries the guest's vote pair to the contract's
    `doubleSign`.
  - `fallback_double_sign_unslashable`: a witness. A ledger reached from its empty state holds
    one seated bond below the anchor's threshold, so the fallback key set signs. Its keys double
    sign at one height and round, none has a registered bond, and `slashDoubleSign` reverts for
    evidence recovered to their addresses (COMM-4.3-8c, LIMIT-12-23).

  The premises are named definitions or hypotheses:

  - `setHashInjective` and `postStateOpening`, the premises of `landed_run_covered`: collision
    resistance of the validator-set hash and the guest's post-state opening discharge them.
  - Byzantine power below a third and the honesty of the other members: section 1's threat
    model. Only `accepted_landings_agree` takes them.
  - The history starts from the empty ledger. Each call through the decision has a height
    at most d. Calls between the decision and report have heights in that interval.
  - `CanonicalRegistration`: the registration adapter accepts only canonical keys whose ckAddr
    is the address of the key (STAKE-4.1-4). `PaysOut`: the token pays out held principal.
  - `Config.valid`: the deployment check of `withdrawalDelay` (PARAM-11-11).
  - `ReportsVotes`, a nonzero address and a generation not past the ledger's: the reporter,
    appendix A's encoding and `ecrecover` discharge them. Only `double_sign_reported` takes them.

  The verifier-failure rollback (section 8) is outside the model, and the evidence window is a
  parameter, not a mechanism. At exit + `withdrawalDelay` the owner's withdraw can come before a
  report in the same block, so the window is half-open. Regressions run one fixture per case.
  They slash at the last admissible block, reject a report one block later after the withdraw,
  reject a cross-round pair and show every premise satisfiable.

- [`ValidatorState`](EtnaModel/ValidatorState.lean) is the CometBFT v0.40.1 validator-state
  arithmetic the app commits in `app_hash`; see [the validator-state report](reports/validator-state.md).

Cryptographic authentication, EVM execution, receipt encoding and refinement to the contracts,
client or proof guests remain external. Bridge fees, quotas, recall and rollback, the switching
multisig's origin latch and its subsequent node and guest checks are outside the models. The current
specification treats unbacked L2 TAIKO and false landings separately. An accepted landing can
still permit an unbacked token withdrawal through the bridge.

## Minimum stake and handover

- In the [handover regressions](tests/Handover.lean) a ready member with 20 units of power
  loses its seat in the full store's block. A minimum raise, voluntary exit and double-sign
  slash all leave 80 of 110 ready in the stored candidate. The live seats have only 60 of 90
  ready, so both checks reject the handover even without a DAO release event. If a new key
  fills the seat at the same stake, its readiness and controller can still change the result.
  Outside handover the DAO blocks that raise before the seat is lost. The regression
  executes it anyway to check the resulting committee at the next full store.
- STAKE-4.1-40a allows one outstanding update across governance routes. The
  [L2 delegate](../../packages/protocol/contracts/layer2/governance/DelegateController.sol)
  reads the first eight bytes of the decoded `onMessageInvocation(bytes)` argument.
  An execution ID of zero skips sequencing and leaves `lastExecutionId` unchanged.
  The [proposal builder](../../packages/protocol/script/layer1/governance/BuildProposal.sol)
  wraps this argument in ABI calldata. The [ledger tests](tests/L2Staking.lean) show why the DAO must
  serialize updates. Reversing two calls changes the final value. A timeout, a failed
  delivery or a replayable execution discarded by recovery leaves a message outstanding.
  A finalized retry resolves that message alone. The DAO must also rule out dispatch under
  the same authorization, even if no messages are in flight. The model takes the message
  inventory and evidence of finality or permanent invalidation as inputs.
- A successful first block-start call resets misses (RECOV-8-59, LIMIT-12-36). The
  [restart case](tests/L2Staking.lean) shows a discarded raise executing again in that block
  and releasing a seat with zero misses and unchanged principal.

### Do separate checks cover a batch?

In [`combinedRelease`](tests/Handover.lean), five independent parties have powers 30, 30,
30, 25 and 20. One 30 is offline. With the minimum at 10, a proposed raise to 25 leaves
85 of 115 ready. Forfeiting the 25 alone leaves 80 of 110 ready. Each passes both tests
against the same pre-batch state. After both calls, the next full store meets the operating
threshold of 90 but only 60 of 90 are ready. The selected candidate cannot commit.

The DAO rejects both call orders, including a raise with a pending forfeiture and
the reverse. Two independent forfeitures can leave 90 of 140 ready between deliveries
even though the atomic pair passes with 90 of 120 ready. A full store cannot observe
an intermediate state within one transaction.

[`delayedRelease`](tests/Handover.lean) runs both delivery orders across the full store
at 256. The second call executes after that store. The committee selected at 256 can
commit at 258, but the next store selects a committee with only 60 of 90 ready at 386.
In [`middleDelivery`](tests/Handover.lean), any one of three deliveries passes and all
three together pass. Two ready members leaving first expose 90 of 140 ready. A one-base-unit
top-up also checks that total stake retains the fraction that voting power rounds down.
The model does not prove bridge delivery or enforce the DAO checks on relayers.

### What can still change before handover?

In [`handoverAfterTopUp`](tests/Handover.lean) the store at 256 shows 80 of 110 ready.
A top-up for the offline member in that block changes only the live seats' power at the
second check at 257. Adding nine leaves 80 of 119 ready and permits handover. Adding ten
gives the offline party one third of the projected power. The DAO defers. If the candidate
were selected at 384, the ready votes could not commit at 386. Giving those ten units to
a ready member instead leaves quorum but fails concentration. The projection includes
observed transactions. Later changes to stake or availability can still prevent a commit.

The [switch procedure](../../packages/protocol/docs/etna/SWITCH.md) applies the same checks
before restoring M after a deferred handover. An anchor can make a message deliverable before
it executes. An unresolved retry blocks handover even if the bridge has no cancellation path.

## Cut ABI and Keccak assumptions

`cutLeafPreimage` encodes the height, EL hash and Comet hash as three ABI words (ENC-A-29).
`cutHashPreimage` encodes the right-padded `ETNA_LAND_CUTS_V1` tag, generation, proof origin,
terminal height and Keccak digest of the ordered packed `bytes32[]` (ENC-A-30). Packing adds
no offset or length word. An empty array hashes the empty byte string.

Lean proves the bounded encodings are injective for the fields compared during overlap.
`landingCutBinding_of_keccak` derives the earlier `LandingCutBinding` using
`CutEncodingMatches` and `CutKeccakBinding`. The latter explicitly assumes that digest equality
implies byte equality for the compared frontier-leaf preimages, compared outer cut preimages,
and compared packed arrays. This models the collision-resistance requirement on those protocol
inputs. Keccak’s implementation and cryptographic security remain external. The Solidity
width premises prevent truncation when composing the hash and byte encodings.

[`tests/CutEncoding.lean`](tests/CutEncoding.lean) checks the bytes for leaves with EL hash
x + 100 and Comet hash x + 200 at height x. For each range, the inner digest is the Keccak-256
hash of the concatenated leaf hashes at heights strictly between the endpoints. These digests
are inputs to the Lean checks of the outer encoding.

## Coverage

The clause inventory has 82 partial and 540 deferred clauses. The [rule map](reports/current-rule-coverage.md)
has 96 partial, 27 supporting and 429 deferred binding rules. It also lists 45 deferred
assumptions and limitations and 153 retired IDs. A partial edge covers only the stated
property or constant. Supporting theorems provide checks that fail Rule P or lack a derivation.
Every theorem cites a clause. The seven claims in `current-coverage.json` cover bitmap decoding,
quorum overlap, fund safety, checkpoint growth, accountable finality, candidate slashability
and staking ledger invariants.

## Review surface

`review-surface.lock.json` records a SHA-256 of the kernel terms of every constant that the
model roots in `scripts/review_surface.py` and the manifest's sourced theorem statements use,
excluding proofs. `python3 scripts/review_surface.py --check` fails if the
lock is stale. The `etna-review-surface` job (`formal--etna-review-surface.yml`) runs on
`pull_request_target` and compares the lock and the gate files between the merge base and the
pull request head. Any difference fails the job until a reviewer applies the
`formal-statement-change` label.

## Verification

Use pinned Lean 4.35.0, Init/Std only. From `formal/etna`, run serially:

```sh
python3 scripts/lint_sources.py
python3 scripts/check_imports.py
python3 scripts/check_spec_coverage.py
python3 scripts/rule_coverage.py --check
lake build
python3 scripts/check_current_vectors.py
python3 scripts/review_surface.py --check
python3 scripts/generate_artifacts.py
python3 scripts/generate_artifacts.py --check
python3 scripts/audit_proofs.py
python3 -m unittest discover -s tests            # fast suite
ETNA_FULL_TESTS=1 python3 -m unittest discover -s tests   # adds the slow mutation suite
```

The audit checks exact types, mechanical roles, allowed transitive axioms, library contents
and a fresh whole-kernel replay. `etna-formal` (`.github/workflows/formal--etna.yml`) runs
these gates with the fast suite on each pull request. `etna-formal-full`
(`formal--etna-full.yml`) runs the full suite and `lake check --paranoid` (independent
kernels) nightly, on pushes to main, on manual dispatch and on pull requests labelled
`formal-full`.
