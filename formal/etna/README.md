# Etna design verification

Lean 4 models and proofs of the Etna design. The authorities are `SPEC.md`, `ACCEPTANCE.md`,
`ANCHORLESS.md` and `SWITCH.md` under `packages/protocol/docs/etna` at
[the reviewed Etna authorities on `main`, `b48e8c39e`](https://github.com/taikoxyz/taiko-mono/commit/b48e8c39e31c5d8c23b34dbeca3eaa1976988c34).
[`current-coverage.json`](current-coverage.json) pins their bytes and the reviewed rule
evidence; [the rule coverage report](reports/current-rule-coverage.md) is generated from it.

**No end-to-end theorem for the current design exists yet.** The proofs cover decoded
transitions, their local properties, and the landing proof's committee chain over consecutive
landings. Under named premises they also cover a governance recovery that lands again and fund
safety on L1. Fund safety means that every checkpoint the Inbox holds ends a chain of certified
landings from the start, and that the L1 Bridge accepts proofs only against such checkpoints.
An overlapping landing's authenticated cut ties the actual L1 frontier to the guest's FI
trace and the Bridge's readable checkpoint under the stated adapter obligations. The L2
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
  (extraData, snapshot seat records, miss bitmap, fallback-key preimage, chain_id). Every
  expectation is computed by the model; the generator also checks each verdict against its own
  reading of the rule and writes nothing on a mismatch. `tests/test_encoding_vectors.py`
  recomputes the encoding vectors from the specification's text.

## Models

- [`L2Staking`](EtnaModel/L2Staking.lean) models immediate seat admission and exit, delayed
  withdrawal, double-sign slashing and DAO forfeiture. Block start counts consecutive misses,
  deducts a penalty at each positive multiple of `missLimit`, releases seats at
  `missReleaseLimit` and snapshots the remaining seats. Regression cases cover release with
  and without a penalty, as well as a top-up that restores a seat while one is vacant and
  reverts while all seats are held. The deployment check accepts the reference minimum of
  1,000,000 TAIKO without a total-supply admission floor. Decoded vote identities distinguish
  empty hashes from present zero hashes. A block start that would record a power of 2^64 or
  more fails (STOR-B-25).
  Token calls and canonical vote encoding and verification are execution adapters.

  `runCalls` applies block starts and transactions at given heights, `runTransfers` collects
  their transfers, and `Reachable` is a run from the empty ledger. Over every reachable ledger:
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
  the chainDomain preimage (ENC-A-6) and the CometBFT chain_id (ENC-A-7, ENC-A-8). keccak256 is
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
  header authentication. The proposal
  policy for moving the anchor at multiples of 1,024 is outside the model's validity checks.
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
  The start and plain recovery write the fixed fallback hash, forced-inclusion delay and
  maximum anchor age into the generation origin. Decoded freshness, due-time and post-start
  schedule lookups use those fixed values. The model also covers the U range (1 to 262,144,
  target 151,200) and the withdrawal-delay bound. A regression checks that a release can
  select fallback for H+2 by taking the released bond's entire stake out of H's snapshot, even
  if the key still signs through fallback. With unchanged candidate voting power, the regressions check
  consecutive heights signed by the candidate and a switch back from fallback. Recovery regressions
  cover the first staking call applying, reverting or finding no code. A new occupant starts
  with zero misses even when it takes the seat before the first call that applies.
  The fallback regression tracks misses across both switches. The first fallback block uses
  its candidate-signed parent, and the first block back on the candidate still uses its
  fallback-signed parent. Processing the zero bit resets the count only when the call applies.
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
  hash, the slot 285 landing records, the forced-inclusion head and tail and the SignalService
  checkpoints. `land` makes the reference Solidity's checks in order, all before any write:
  range and origin record, leaves, FI head, reference block and blobs, then one verifier call on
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
  - `ExecutionLive`: a valid block c + 1 exists that consumes at most the next queued FI entry.
    The L2 execution layer and proposers discharge it.
  - `L1Live`: the reference block is past, readable and holds the origin record, the transaction
    carries 1 to 6 blobs, and the SignalService write is permitted. L1 and the lander discharge it.

  No premise is about the old generation's staking state, validator set or pending updates.
  After `recoverWithFallback`, while the landed anchors prove the sentinel, the guest and the
  node use the fallback key set at every landed height of the new generation, whatever L2
  staking state c holds. Regressions reject each failing check and accept a valid landing, and a
  fixture whose snapshot a captured committee holds recovers and then lands c + 1 with a
  fallback commit. Reentrancy, events, voided landing records and `recover`'s FI blanking and
  `rules` word are outside the model.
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
  and Bridge run that the guest cut at c matches both EL and Comet hashes and the FI cursor of
  c's record, the first new header links to that Comet hash, and only (c,h] extends the stored
  frontier. The FI trace resumes at the actual L1 head, consumes exactly the remaining interval,
  and ends at the new L1 head. The new state root is readable by Bridge and the previous records
  and roots remain available. This uses `VerifierSound`, transaction-local cut and leaf binding,
  and `ExecutionChecksFI`, which the guest/EL adapter must discharge by matching the certified
  cursor trace to `Forced.run` on the same blocks.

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
  - `candidate_double_sign_slashable`: when decision at d chooses the candidate snapshot that
    d's block start recorded, that set signs d + 2, and each member is a seated bond with power
    floor(effStake / vp_unit). Through any staking calls at heights from d up to a report below
    d + 2 + U + EW, the bond stays registered and unwithdrawn, and while it holds principal,
    `slashDoubleSign` takes all of it. The proof rests on `withdrawalDelay ≥ U + 2 + EW` from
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
  - `L2Staking.Reachable`: the ledger is a run of modeled calls from its empty state, the
    premise of the staking ledger theorems that the proof reuses.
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
- [`Forced`](EtnaModel/Forced.lean) models the rule each block applies to the forced-inclusion
  queue head (7.2) and runs of one generation's blocks. `step` takes the origin record of the
  block's generation, and `due`, the only due-time definition, reads `forcedInclusionDelay` from
  it (FI-7.2-3, RECOV-8.4-3). For one block:
  - `step_consumes_head` and `step_witness_matches_queue`: an accepted block keeps c, or moves it
    to c + 1 only with c below the tail and entry c's authenticated witness. With c at or above
    the tail it carries no witness.
  - `step_inclusion_advances` and `step_advance_before_due`: an entry that is transaction 0
    moves c before or after due, and before due nothing else moves it.
  - `step_due_head_moves`, `step_skip_requires` and `step_ineligible_due_skipped`: a due head
    below the tail never stays. A skip needs the entry due, raw bytes of its hash within 8,192
    bytes, and ineligible bytes or a completed-empty build. Ineligible bytes skip without the EL.
  - `step_waiting_iff` and `step_unavailable_never_decides`: a block waits exactly when a due,
    eligible entry that is not included meets an unavailable build. Otherwise an unavailable
    build gives the result every completed build gives.
  - `due_at_block_time`: under a fresh anchor, block time at least the entry's time plus
    `forcedInclusionDelay` and `maxAnchorAge` from one origin record makes the head due.

  Along a `run` (`run_cursor_steps`, `run_consumes_in_order`, `run_serves_due_head`), the cursor
  moves by 0 or 1 per block. The blocks that move it consume exactly the entries from the first
  cursor to the last, each once and in queue order, and every block whose anchor shows the head
  due consumes it. Canonical parsing and signatures, the raw bytes' hash, transaction 0, the
  storage proof and the given-list build are adapter outputs. Regressions show one entry and
  anchor due under one generation's record and not under another's, and run four blocks under
  both records. `overlap_settles_suffix` uses `run_drop` to bind overlapping landings to
  the cursor trace under `ExecutionChecksFI`. Admission and sweeping (7.1) stay open.

Cryptographic authentication, block-start gas and receipts, and refinement to the contracts,
client or proof guests remain external. Bridge fees, quotas, recall and rollback, the switching
multisig's origin latch and its subsequent node and guest checks are outside the models. The current
specification treats unbacked L2 TAIKO and false landings separately. An accepted landing can
still permit an unbacked token withdrawal through the bridge.

## Forced inclusion at the implementation boundary

The current native/SGX Raiko2 path binds original execution envelopes to the supplied range,
strictly replays the matched blocks and checks the digest before signing. It checks the cursor
count and increments, requires equal origin and terminal cursors, rejects every FI witness and
opens Inbox slot 281 under every covered anchor, including inherited anchors. The queue check
requires `tail ≤ originCursor`. These are the inputs of `PhaseOneChecks`.
`executionChecksFI_of_phaseOne` proves that they imply `Forced.run` on the same blocks and the
same cursor list, including when the starting cursor is nonzero.
[Raiko2 acceptance](https://github.com/taikoxyz/raiko2/blob/acac2d949258c34ba454298e991034e21204ab95/crates/guest-common/src/etna/context.rs#L119-L145) ·
[strict EL replay](https://github.com/taikoxyz/raiko2/blob/acac2d949258c34ba454298e991034e21204ab95/crates/guest-common/src/etna/execution.rs#L55-L88) ·
[queue check](https://github.com/taikoxyz/raiko2/blob/acac2d949258c34ba454298e991034e21204ab95/crates/protocol-etna/src/anchor.rs#L139-L156) ·
[SGX entry point](https://github.com/taikoxyz/raiko2/blob/acac2d949258c34ba454298e991034e21204ab95/crates/sgx-runtime/src/etna.rs#L58-L81)

The witness-bearing path models the decoded Rust client's `forced::check` and
`engine::forced::verify_forced`, followed by the cursor update in `FinalizeBlock`.
`clientCursor_refines_step` covers the successful outcomes of the real split, and
`executionChecksFI_of_clientRun` composes them over the exact segment. The source projection
must supply the authenticated anchor timestamp and queue tail, the Inbox entry proved at the
cursor, and transaction zero from the accepted execution body. The witness eligibility fields
reflect `decode_eligible`. A completed empty singleton represents a build with the exact
committed parent, candidate attributes and witness transaction, under the pinned EVM rules.
Retained, incomplete and mismatched builds do not justify advancing the cursor. A witness-capable
guest must wire this trace to its own accepted blocks and public cut cursors. The current
Raiko2 path rejects that input before attesting to it.
[ABCI witness classification](https://github.com/taikoxyz/taiko-mono/blob/214cf1f5113260bbeeb8751182f95789a07e2d00/packages/taiko-client-rs/crates/abci/src/forced.rs#L133-L209) ·
[singleton confirmation](https://github.com/taikoxyz/taiko-mono/blob/214cf1f5113260bbeeb8751182f95789a07e2d00/packages/taiko-client-rs/crates/abci/src/engine/forced.rs#L38-L61) ·
[cursor update](https://github.com/taikoxyz/taiko-mono/blob/214cf1f5113260bbeeb8751182f95789a07e2d00/packages/taiko-client-rs/crates/abci/src/app/finalize.rs#L828-L833) ·
[pinned Alethia singleton tests](https://github.com/taikoxyz/alethia-reth/blob/aa89a01aad2f127e342e39fd069352b2e4ebcf86/crates/payload/src/builder/execution.rs#L734-L785)

## Cut ABI and Keccak assumptions

`cutLeafPreimage` uses four ABI words in order: height, EL hash, Comet hash and FI cursor.
`cutHashPreimage` uses the five outer ABI words: the right-padded `ETNA_LAND_CUTS_V1`
tag, generation, proof origin, terminal height and the Keccak digest of the ordered packed
`bytes32[]`. Packing adds no offset or length word, and an empty array hashes the empty
byte string. [EtnaInbox cut comparison](https://github.com/taikoxyz/taiko-mono/blob/d6161b84393dcc18656be1908c829863256f8597/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L721-L738) ·
[outer commitment](https://github.com/taikoxyz/taiko-mono/blob/d6161b84393dcc18656be1908c829863256f8597/packages/protocol/contracts/layer1/etna/impl/EtnaInbox.sol#L354-L372)

Lean proves the bounded encodings are injective for the fields compared during overlap.
`landingCutBinding_of_keccak` derives the earlier `LandingCutBinding` using
`CutEncodingMatches` and `CutKeccakBinding`. The latter explicitly assumes that digest equality
implies byte equality for the compared frontier-leaf preimages, compared outer cut preimages,
and compared packed arrays. This models the collision-resistance requirement on those protocol
inputs. Keccak’s implementation and cryptographic security remain external. The Solidity
width premises prevent truncation when composing the hash and byte encodings.

`tests/CutEncoding.lean` checks byte-for-byte against the pinned contract vectors. At #22286
head `d6161b843`, Foundry ran `test_cuts_LeavesAndCutHashes`, `test_cutLeaf_fourWords` and
`test_land_ChecksTheCutTableLeafAboveTheOrigin`. The latter exercises the actual Inbox's
frontier leaf and statement checks. [Contract vectors](https://github.com/taikoxyz/taiko-mono/blob/d6161b84393dcc18656be1908c829863256f8597/testdata/etna_vectors/vectors.json) ·
[Foundry range tests](https://github.com/taikoxyz/taiko-mono/blob/d6161b84393dcc18656be1908c829863256f8597/packages/protocol/test/layer1/etna/EtnaVectors.t.sol#L682-L737)

## Coverage

The clause inventory is **73 partial / 557 deferred** clauses. The rule map has **83 partial /
31 supporting / 481 deferred** binding rules, 47 deferred assumption and limitation rows and
101 retired IDs. A `partial` edge is narrow property or constant evidence, never proof of the
whole rule; `supporting` theorems are guards that fail Rule P or are not derived. Every theorem
cites a clause. Eight claims in `current-coverage.json` rest on property theorems: the miss
bitmap decoding, the overlap of two commits that pass the guest's check, fund safety,
checkpoint growth, accountable finality, the slashability of a candidate's double sign, the
order in which a run of blocks consumes the forced-inclusion queue and the staking ledger's
invariants.

## Review surface

`review-surface.lock.json` records a SHA-256 of the kernel terms of every constant that the
model roots in `scripts/review_surface.py` and the manifest's sourced theorem statements use
(1092 at this revision), but no proof. `python3 scripts/review_surface.py --check` fails if the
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
