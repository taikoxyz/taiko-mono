# Etna design verification

Lean 4 models and proofs of the Etna design in [`SPEC.md`](../../protocol/docs/etna/SPEC.md) and
[`ANCHORLESS.md`](../../protocol/docs/etna/ANCHORLESS.md).
To read what is proved, run `python3 ../scripts/statements_page.py .` after `lake build` and open
`.lake/STATEMENTS.html`, or download `etna-statements` from an `etna-formal` run. The page shows each
headline claim in words beside its Lean statement, its assumptions, and every rule of the
specification with the theorems that reach it.

**No end-to-end theorem for the current design exists yet.** The proofs cover decoded transitions,
their local properties, and the landing proof's committee chain over consecutive landings. Under
named premises they also cover a governance recovery that lands again and settlement on L1. While
every landing the Inbox holds is certified, each checkpoint above the start was signed by its
committee and certified landings lead back from it to the start. For a message that was `NEW` at the
start, the L1 Bridge then pays only for proofs against such checkpoints or those the SignalService
held at the start. For an overlapping landing, the guest's cut at the current L1 checkpoint binds
both the EL and Comet hashes. The Bridge can read the new checkpoint after settlement. The L2
staking ledger's invariants hold along every run of modeled calls and block starts. While its total
stake is within the TAIKO supply and registration accepts only valid canonical keys, a snapshot of
that ledger that lists a member is a valid committee. When a candidate signs the fork height of two
conflicting landings and their commits that cover it share a height and round, the members that
signed both hold more than a third of the set's voting power. A report within the evidence window,
in a call that is not reentrant and whose token payments succeed, takes the principal that is still
in each one's bond. That can be zero, so the proofs give no lower bound on the stake that is
slashed. Refinement to the contracts, the client and the guests remains open. CI replays random runs
of the staking ledger on `EtnaStaking.sol` and of the L1 Inbox on `EtnaInbox.sol`, and compares the
state that they store. That is a test, not a proof. It does not cover events, revert reasons, the
reentrancy lock, ownership transfer, pausing, or upgrades other than a change of `maxAnchorAge`.

The launch checklist uses an operating `minTotalStake` so the first usable snapshot at H
selects the candidate at H+2. The decoded committee regressions check the threshold boundary
and the origin's two fallback heights. Operator readiness, Unzen switch rehearsal, and a
real two-proof landing of the last fallback block after a halt are network acceptance tests.
See [the launch and recovery checklist](../../protocol/docs/etna/ACCEPTANCE.md).

## Libraries

- `EtnaModel`: definitions, structures and transitions; no theorems.
- `EtnaStatements`: the headline statements, each a definition of type `Prop`. Review these to
  see what the package claims.
- `EtnaProofs`: the theorems about the model. The text of a headline theorem is on its
  statement. Any other theorem without a docstring is a step of a proof.
- `EtnaWitnesses`: concrete runs, boundary cases and counterexamples. They show that the premises of
  the theorems can hold together and that the model rejects what it should.
- `EtnaVectors`: `lake exe etna-vectors` ties the model to the implementations.
  - `--write` writes seat records and random runs of the staking ledger and of the L1 Inbox to
    `testdata/etna_current_conformance`. Tests in `packages/protocol` and
    `packages/taiko-client-rs` read them, so a change of a rule that they cover fails there until
    the implementation follows. The [vector
    README](../../../testdata/etna_current_conformance/README.md) gives the readers, the format and
    what the replays do not cover.
  - `--check` compares the model's encodings with `testdata/etna_vectors/vectors.json`, which the
    contracts, the client and the guests share.

## Models

- [`L2Staking`](EtnaModel/L2Staking.lean) models immediate seat admission and exit, delayed
  withdrawal, double-sign slashing, DAO forfeiture and `setMinStake`. The deployment value
  initializes `State.minStake`. Only the DAO caller can update it. A raise releases seats below the
  new value in seat order without setting exits or changing the stored candidate. A decrease leaves
  former occupants seatless until an eligible top-up takes a vacant seat. A nonzero `registrar`
  restricts new seats to allowed keys. Only that registrar can change a flag. Revocation leaves an
  occupied seat in place. A top-up on that seat still succeeds, but the bond needs permission to
  regain a released seat. The [regressions](EtnaWitnesses/L2Staking.lean) exercise these cases and
  reuse the stored flags with a different registrar. Proxy upgrades themselves are outside the
  model.

  `slashDoubleSign` takes one generation for both votes. It looks up the bond by the recovered
  signer. Withdrawal clears the owner, so registration requires a nonzero caller. [Ledger
  regressions](EtnaWitnesses/L2Staking.lean) cover registration and penalties at the live minimum,
  all 128 releases, opposite delivery orders and recovery from a checkpoint. Block start counts
  consecutive misses, deducts a penalty at each positive multiple of `missLimit`, releases seats at
  `missReleaseLimit` and stamps `snapshotHeight` on success. The first successful call of a
  generation and the first successful call in each new 128-block interval copy the live seats and
  total stake after penalties and releases. A retry after a missed boundary leaves the next absolute
  boundary unchanged. Between full stores only the stamp changes (STAKE-4.2-7, STAKE-4.2-7a).
  Regression cases cover release with and without a penalty, as well as a top-up that restores a
  seat while one is vacant and reverts while all seats are held. The deployment check accepts the
  reference minimum of 1,000,000 TAIKO without a total-supply admission floor. Decoded vote
  identities distinguish empty hashes from present zero hashes. A block start that would record a
  power of 2^64 or more fails (STOR-B-25). Token calls and canonical vote encoding and verification
  are execution adapters.

  `runCalls` applies block starts and transactions at given heights, `runTransfers` collects
  their transfers, and `Reachable` is a run from the empty ledger. Over every reachable ledger:

  - `unlisted_key_cannot_take_seat`: while a registrar is set, a key off the allowlist cannot
    register or regain a seat with a top-up.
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
    moves earlier, and a withdrawal is never undone and comes `withdrawalDelay` blocks or more after
    the exit. The forfeiture flag is never reset, and the call that sets it makes the exit the lower
    of the old one and its height.
  - `block_start_releases_missed`: after a block start no occupied seat's miss count reaches
    `missReleaseLimit`.
  - `reachable_snapshot_power`: under `Config.valid` every snapshot power is at least 1 and
    below 2^64.
  - `forfeited_never_seated`: a bond forfeited along calls below height 2^48 − 1 has an exit and
    never holds a seat again. At height 2^48 − 1 a bond without an earlier exit gets min(no exit,
    height), the no-exit value, and a regression reseats such a bond with a top-up in that block.
    The model rejects `requestExit` at that height. The contract accepts it, releases the seat and
    leaves the bond without an exit.
  - `run_conserves_principal`: under `Config.valid` the transfers in equal the transfers out
    plus the principal of all bonds, and a withdrawn bond holds none.
  - `principal_loss_has_cause`: a call that lowers a bond's principal is a counted miss at a
    multiple of `missLimit`, the owner's withdrawal after the delay, a double sign by the bond's key
    or the DAO's one forfeiture. `PrincipalLoss` gives the balance each leaves and the call's
    transfers: a withdrawal pays the whole principal to the recipient that the owner named, a slash
    pays the caller the bounty, rounded down, and `slashSink` the rest, and forfeitures and block
    starts pay only `slashSink`. What `slashSink` does with the tokens is outside the model.

  That `snapshotTotalStake` fits a uint256 is not shown. Regressions run one trace through misses,
  release and reseat, count its transfers, forfeit and top up at both heights, and fail a block
  start on a power one unit too wide.

- [`Encoding`](EtnaModel/Encoding.lean) defines appendix A's big-endian integers and ABI words,
  the chainDomain preimage (ENC-A-6) and the CometBFT chain_id (ENC-A-7, ENC-A-8).
  `min_stake_encoding` checks the 36-byte call and the single topic and data word of
  `MinStakeUpdated`. `key_allowed_encoding` checks the 68-byte `setKeyAllowed` call, indexed
  address and boolean data word of `KeyAllowedSet` (ENC-A-54, ENC-A-55). Selectors and event
  signature hashes are constants. `bounded_anchor_fits` proves the encoded anchor fits
  262,144 bytes given the RLP layout bound and the header and path limits in ENC-A-21a.
  Decoding the envelope and proving the MPT node bounds remain external. keccak256 is
  not modeled: `ChainIdsFrom` states that a chain_id adapter, such as `Land.GuestRules.chainId`,
  applies it to the preimage. Big-endian fields round-trip (`readBE_bytesBE`,
  `bytesBE_readBE`). Every chain_id is 48 ASCII characters (`cometChainId_ascii`) that keep all
  256 digest bits (`cometChainId_injective`). Where keccak256 does not collide on two chainDomain
  preimages, equal chain_ids come from equal chain ids, Inbox address and generation
  (`cometChainId_binds_domain`, `chainIds_separate_generations`).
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
  (`candidateMembers_wide_record`). When the fallback hash is keccak256 over the preimage, two key
  lists whose preimages do not collide open one fallbackKeysHash only if they are equal
  (`fallback_opening_unique`).
- [`PerBlockGuest`](EtnaModel/PerBlockGuest.lean) models the decoded validator openings at a
  landing's proof origin and checks the required commits at the terminal height and at signing-set
  changes. Two commits that pass that check for one signing set share signers holding more than a
  third of its voting power; fallback key power carries no guarantee of slashable collateral. Its
  proof-origin anchor supplies only the two fallback settings for p+2. Ancestry authentication,
  including EIP-2935 history links and the reference-header budget, is an adapter boundary, as is EL
  and Comet header authentication. Proposers reconsider the anchor at multiples of 64 and in the
  other cases in CONS-3.3-4. This policy is outside the validity checks.
  `validCommit_needs_blocking_group` proves that any commit includes positive signed power from each
  group holding at least one third of that height's power. For a waiting group, this only rules out
  a commit if none of its previous votes can count (LIMIT-12-2). The [handover
  regressions](EtnaWitnesses/LandingSegment.lean) check the strict quorum boundary. A validator with
  one third of the power must appear in the commit. A validator waiting in FinalizeBlock at 42 can
  have no power at 43 and be required again at 44. The examples check committees and commits. ABCI
  waits and retries need the network test in ACCEPTANCE section 2.
- [`LandingSegment`](EtnaModel/LandingSegment.lean) models a landing's blocks (p,h]. Each block
  carries its Comet header with the last_block_id hash, the hash that opens the header, its EL hash,
  the 4.3 decision words of its post-state and an optional commit. `acceptSegment` checks
  consecutive heights and the last_block_id links, which are empty only for the generation's first
  block. It checks both validator hashes of every block against the sets from `boundarySets` and
  `decision`, and requires a commit at h and wherever the next block's signing set differs. In an
  accepted landing every block is an ancestor, through last_block_id links, of a block whose commit
  passes `validCommit` for its own set, which signs every height between. Consecutive accepted
  landings join into one, and a run of them from the origin gets the sets `signingSet` gives from
  the landed post-states. The joins rest on three stated premises. The landings that start at o or
  one block above it open the same key list for the origin's fallback key hash, and later landings
  open none. Two valid sets that the run's checks read (`setsRead`) have one validator-set hash
  exactly when they list the same members in some order. The opening at a terminal block's height
  and EL hash returns its executed post-state. 4.3 lists a set in seat order and a CometBFT header
  hashes it by power and address, so the hash fixes the members and not the order. The premise on
  this hash covers only the sets of that run, because no 256-bit hash is injective on all valid
  sets, and the regressions use a hash that collides elsewhere. `stock_hash_binds_sets` derives it
  for CometBFT's hash and one pair of sets, when their leaves do not collide and the set's keys have
  distinct addresses. `landed_sets_read` proves that each 4.3 set over the landed post-states is in
  `setsRead`, which also holds the openings that the landings supply and the sets for the two
  heights after each landing. Regressions cover a candidate-to-fallback switch, its missing commit,
  a trigger shifted by one block and the generation's first header.
- [`L2StakingProtocol`](EtnaModel/L2StakingProtocol.lean) connects the parent staking state and
  block-start transition to validator updates. Reverted calls preserve staking state, and a no-code
  call can clear the storage of a touched empty genesis account. The committee decision reads the
  stored post-state snapshot even after a revert. A local EL execution fault prevents the
  transition. Block start decodes the 29-byte `extraData` field, rejects a generation other than the
  chain's and passes the decoded generation and miss bitmap to the staking call. The Inbox slice
  holds the checkpoint height c, which the start write sets to S with S's EL hash and landing
  record, and which only `land` advances. `recover(expectedC, expectedRecoveryNonce, validUntil,
rules)` starts the next generation at c. `same_nonce_same_generation` proves that matching the
  nonce also fixes the generation over a run of modeled calls. `recover_schedule` checks that
  recovery clears the stop in slot 260. Zero keeps pending rules. A nonzero value must activate
  exactly `nextRules + 1`. The start and recovery copy the fallback hash and the implementation's
  maximum anchor age into the generation record at slot 258. Freshness and post-start schedule
  lookups use the recorded age. `fresh_anchors_agree_on_schedule` proves that two anchors that are
  both fresh for a block give it the same ruleset and planned stop, whatever `scheduleRules` and
  `scheduleStop` calls come between them (section 10.1), if the parent's timestamp is not after the
  block's. A regression shows that a stale anchor can disagree. `snapshot_forms_committee` proves
  that a reachable ledger's snapshot decodes to its occupied records in seat order and passes every
  check of 4.3 for each threshold that its total meets, if it lists a member, its total stake is at
  most 10^27 base units and registration accepts only valid canonical keys. A regression reaches
  that total. In another, a larger supply lets two bonds with powers `maxPower` and 1 through, and
  the candidate is refused. `anchor_origin_fits` proves that the L1 start block must fit the 48-bit
  anchor number for any decoded header to reach the generation floor. The model covers the U range
  of 1 to 262,144 blocks and the withdrawal delay. The [block-start
  tests](EtnaWitnesses/L2StakingProtocol.lean) compare a seat release between stores with the same
  release at a boundary. Only the latter changes the stored total immediately. With unchanged
  candidate voting power, the regressions check consecutive heights signed by the candidate and a
  switch back from fallback. Recovery regressions cover the first staking call applying, reverting
  or finding no code. A new occupant starts with zero misses even when it takes the seat before the
  first call that applies. The fallback regression tracks misses across both switches. The first
  fallback block uses its candidate-signed parent, and the first block back on the candidate still
  uses its fallback-signed parent. Processing the zero bit resets the count only when the call
  applies.

- [`NodeRun`](EtnaModel/NodeRun.lean) models a node's run of one generation: the CometBFT genesis at
  the origin o, whose sets for o + 1 and o + 2 are the origin's fallback keys at power 1, then for
  each block H its block start on the parent's post-state, the staking calls of its transactions,
  and the update list FinalizeBlock(H) returns, `changesFor` from the set for H + 1 to the 4.3
  target. The next block starts from the state after those calls. A stated premise says the
  adapter's addresses fit 160 bits and are injective on the keys of the run's 4.3 sets
  (`signingKeys`). It cannot cover every valid key, because there are more of them than 160-bit
  addresses, and the fixture has two valid keys that share one. Under it, the CometBFT set for each
  height the run reaches holds exactly the keys and powers `signingSet` gives over the run's own
  post-states. `node_update_accepted`: stock CometBFT also accepts every other target that passes
  `validMembers`, if the addresses are injective on the target's keys too: `validMembers` rejects a
  repeated key, not two keys that share an address. `node_signs_landed`: the node and guest agree
  under two more premises, beside those of `landed_run_covered`. Under execution equivalence each
  landed block carries the decision words of the node's post-state at its height. The node's genesis
  and the landings open the same key list for the origin's fallback key hash. Then at every landed
  height the set the guest checks is the node's 4.3 set, and the CometBFT set that the node holds
  for that height has exactly its keys and powers. The node casts no votes in this model, so nothing
  here shows that it signed. Regressions run six blocks that switch to the fallback key set and
  back, and build an accepted landing from the node's blocks. A landing that opens its first two
  sets in CometBFT's order instead of seat order is accepted too. A key registered in block 127
  signs from block 130, after the full store at 128. From the genesis set CometBFT accepts a target
  of 129 members. It halts on a target that lists a new key at two powers, gives a new key power 0
  or sums above MAX. 4.3's valid-set check rejects all four targets. EL execution other than the
  staking calls, the ABCI transport, consensus and the hand-over at a recovery are outside the
  model.
- [`CheckpointStart`](EtnaModel/CheckpointStart.lean) models a start from a landed checkpoint s
  more than two blocks above the generation's start o. The light client opens the header at s by
  its trusted Comet hash and follows last-block hashes to s − 2. It accepts three sets whose hashes
  these two headers carry: the header at s − 2 also names the set that signs s − 1. CometBFT checks
  the header at s − 1 by a commit, so the model reads no set from it. `start_sets_are_4_3` proves
  that they are the 4.3 sets that sign s − 2, s − 1 and s, up to order, read over the landed
  post-states. The light client does not run 4.3's valid-set check, so the hash premise here
  compares each valid set that the run reads with the three supplied lists. `stock_hash_binds_sets`
  allows such a list too. `started_node_agrees` adds the premises of `node_signs_landed`. It proves
  that the state built from the accepted sets is the full node's after s − 2. From the full node's
  staking state there, the run over the following blocks is the rest of the full node's run.
  `start_window_covers_checkpoint` proves that every checkpoint a block from s − 1 on may prove
  under U lies at or above max(o, s − U − 1). Regressions start the `NodeRun` fixture at every
  landed height above o + 2. They refuse sets one block late, altered sets, a wrong trusted hash
  and any start at o + 2. Proposer priorities, stored proposers, the chain id, the commit and
  app_hash of the header at s − 1 and the bootstrap's own code are outside the model.
- [`Land`](EtnaModel/Land.lean) adds the L1 `land` transition. The Inbox slice gains c's EL hash,
  the slot 257 landing records and the SignalService checkpoints. `reachable_parent_generation`
  proves that a retained parent above the generation start belongs to the current generation. The
  start itself can retain an older record. `land` makes the reference Solidity's checks in order,
  all before any write: range and origin record, leaves, reference block and blobs, then one
  verifier call on the statement hash. The update commits only if the SignalService write succeeds.
  A zero state root or a failed write reverts the whole call. Hashing, the statement encoding, the
  verifier and the SignalService write permission are adapters. `Step` is one modeled Inbox call
  after the start write, and `Reachable` is the start write at S with the start's hash followed by
  any sequence of steps. From every reachable Inbox state, the owner's `recoverWithFallback` for c
  and the current nonce, with rules zero and by `validUntil`, succeeds while the counters and R's
  words fit, as does `setFallbackKeys` with valid keys followed by `recover`. Either writes the next
  origin at c with the fallback key hash the Inbox then holds. After either path the landing (c, c +
  1] is accepted and moves c to c + 1; the proof builds that one-block segment and does not assume
  that `land` succeeds (`recovery_lands_again`). Its premises are these, each about that one
  landing:

  - `ProofComplete` (MODEL-1-1, MODEL-1-2): if the landing's statement is certified, both verifiers
    accept a proof of it. The guests, the provers and the pinned verifier discharge it.
  - c's record has a nonzero EL hash. `land` does not check the hash that it writes, and step 2
    rejects an origin record with EL hash 0, so one such landing would block every later generation.
    For a certified landing that hash is a keccak256 digest, so 0 would need a preimage of the zero
    hash.
  - `FallbackSigns`: more than 2/3 of the origin's fallback keys sign c + 1. The holders of
    those keys, running stock CometBFT from the generation's genesis, discharge it.
  - `ExecutionLive`: a valid block c + 1 exists under the new origin.
    The L2 execution layer and proposers discharge it.
  - `L1Live`: the reference block is past, readable and holds the origin record, the transaction
    carries 1 to 6 blobs, and the SignalService write is permitted. L1 and the lander discharge it.
  - c + 1 fits uint48, and `maxBatchBlocks` is at least 1.

  No premise is about the old generation's staking state, validator set or pending updates. After
  `recoverWithFallback`, while every landed anchor proves the sentinel with the fallback key hash
  of the recovery and its key list, the guest and the node use that fallback key set at every
  landed height of the new generation, whatever L2 staking state c holds. The other premises are
  those of `node_signs_landed`. The sentinel alone does not fix the keys. In a regression an anchor
  carries new fallback keys under the same sentinel, and they sign from two blocks later.
  Regressions reject invalid ranges, leaves, proofs and checkpoint writes and accept a valid
  landing, and a fixture whose snapshot a captured committee holds recovers and then lands c + 1
  with a fallback commit. `Step` includes the owner's `scheduleRules` and `scheduleStop` calls.
  Reentrancy and events are outside the model. `Settlement` models voided records.

- [`SignalService`](EtnaModel/SignalService.lean) models the shared read path with a decoded
  root resolver and Merkle verifier. Both entry points require a proof, bind it to the
  resolved root and write no received-signal cache. Regressions exercise checkpoint
  precedence and the L2 beacon-root fallback.
- [`Bridge`](EtnaModel/Bridge.lean) puts the L1 Bridge on that read path. `processMessage`
  verifies and consumes a signal in one call, and a retry of a `RETRIABLE` message takes no
  proof. Each call runs under the SignalService's root resolution at that moment. Over every
  call sequence, a message that was `NEW` at the start and is left `RETRIABLE` or `DONE` was
  verified against the resolution of the call that processed it, so voiding a checkpoint later does
  not revoke it.
- [`Funds`](EtnaModel/Funds.lean) defines the start write's record, the record and the SignalService
  checkpoint that a landing writes, and the store that the L1 SignalService reads: the landings'
  checkpoints and `atStart`, those saved up to the start write. These are block 0's on a new network
  and the Unzen Inbox's on a switching network (START-10-5).

  - `checkpoints_only_grow`: from every reachable state, each modeled call keeps or raises c. It
    leaves the record at every height at or below c as it was, and it keeps the state root of every
    checkpoint a landing saved readable at its height. The modeled calls include no upgrade. The single
    exception to "Finality" in the specification is the settlement rollback that a DAO upgrade
    executes after verifier failure (RECOV-8-27), which `Settlement` models.
  - `land_reuses_proof_at_cut`: an input, leaf vector, blob list and proof that `land` accepts are
    accepted unchanged at a competing frontier c with p < c < h. The generation, the record at p,
    the reference block's hash and the blobs must be the same as before, the frontier must match its
    cut, and the SignalService must permit the checkpoint write.
  - `overlap_settles_suffix`: the guest cut at c matches both hashes of the stored record, for every
    segment that certifies the landing's statement and whose cut hashes do not collide with the
    submitted ones. The first new header links to that Comet hash. Only (c,h] extends the stored
    frontier. The Bridge can read the new state root, and earlier records and roots remain
    available.

- [`Settlement`](EtnaModel/Settlement.lean) composes the landing, recovery, committee and Bridge
  rules, and models the rollback after verifier failure (section 8). `History` is the start write
  followed by any sequence of Inbox calls, Bridge calls and rollbacks. A landing in it is either
  certified, or one that a failed verifier accepted and about which nothing is known.

  While every landing the Inbox holds is certified, a rolled-back state included:

  - `landed_checkpoints_signed`: the committee that 4.3 prescribes signed each checkpoint above S. A
    chain of certified landings leads to the checkpoint from the record at its generation's start,
    which is the start write's or itself such a checkpoint, so a recovery adds no root. Its block
    carries a commit of more than two-thirds of the voting power of the set for its height. That set
    follows from the generation record's fallback keys and the landed blocks' own post-states,
    across landings with any retained parent, recoveries and rollbacks.
  - `bridge_pays_for_signed_checkpoints`: a message that was `NEW` at the start write and that the
    Bridge completes, on a retry too, has a proof against one of two kinds of checkpoint. The
    SignalService held it at the start, or a landing saved it, the committee signed it and the
    SignalService still holds it. The theorem does not say that a checkpoint of the first kind is
    still there. A message that the Unzen Bridge left `RETRIABLE` is outside: its retry takes no
    proof, so nothing here shows what authorized it.

  After a failure, whatever calls and bad landings came since:

  - `rollback_restores_trusted`: the rollback restores the checkpoint, the landing records and
    the SignalService checkpoints of the state before the first bad landing, and changes nothing
    else but the recovery nonce, which it increments. It voids every later record and loses no
    trusted one.
  - `rollback_voids_authorizations`: no recovery authorized for the nonce at the rollback, or for an
    earlier one, executes after it. An authorization for a later nonce is not covered.
  - `no_landing_below_start` and `history_recovers_at_checkpoint`: when a recovery happened above
    the restored checkpoint, its generation can land nothing. The owner's new recovery from the
    restored checkpoint succeeds under the bounds above and starts the next generation there.

  No premise is about consensus, an honest majority or stake. Each is about the landings of the
  history alone, because a premise about every possible statement or set would fail for any 256-bit
  hash:

  - Every landing that `History` calls certified has a segment that the guest accepts from p's
    record with the landing's statement, and that segment's execution is valid (`LandsCertified`).
    The soundness of both proof systems, their guests and the statement encoding discharges it.
  - Before the start write the Inbox holds no generation, checkpoint or landing record. The model
    starts there, and no check in `setEtnaGenesis` or `land` replaces the premise. The Inbox
    proxy must be created without them (START-10-1). On a switching network the DAO checks this
    through the proxy's storage root before it schedules Etna (START-10-5d). A
    [regression](EtnaWitnesses/Land.lean) plants all three under the right owner and settings: the
    start write then fails, and `land` builds on the planted start.
  - The start write's S and hash are correct. On a new network the DAO's initialization writes the
    genesis hash (START-10-5). On a switching network `setEtnaGenesis` takes the Unzen Inbox's last
    finalized hash at the height that the multisig names (LAND-6.1-8a).
  - `PostStatesOpen`: at the terminal blocks of the landings that lead to a record, the decision
    words that a later landing opens are those its execution produced. The execution proofs
    discharge it.
  - Each certified landing's reference block is on the Inbox's own L1 chain, so the slot 258
    record that the guest opens in it is one the Inbox held. `land` reads the block hash from L1
    itself.
  - `HashesBind`: the valid sets that the landings leading to a record read have one validator-set
    hash exactly when they list the same members, and the key lists opened there for the origin's
    fallback key hash are the same. `landed_checkpoints_signed` proves that a chain of certified
    landings exists without this premise. It proves the committee's signature for every such chain
    that meets this premise and `PostStatesOpen`.
  - The rollback names the state before the first bad landing as trusted, and the same upgrade
    revokes each message that became `RETRIABLE` since then (`Revokes`). The DAO discharges both
    when it writes the upgrade. RECOV-8-27a asks the upgrade for more: it revokes from the start of
    the first bad landing's L1 block. `Revokes` allows that, so the theorems cover it.

  The contracts hold no rollback code: the specification leaves it to the upgrade. These theorems
  say what follows from an upgrade that meets these premises, not that an implementation meets
  them. Outside the model are the pause (RECOV-8-25), payments made between the bad landing and the
  rollback, which stay lost (RECOV-8-35), other contracts that read a bad checkpoint, the staking
  ledger and node rules under a rollback, the wait of the new recovery for outstanding
  forfeiture authorizations (RECOV-8-34), and the landing that follows it, which needs the premises
  of `recovery_lands_again`.

  The [regression](EtnaWitnesses/Settlement.lean) meets every premise on one history. It lands four
  times, with a parent at o, at o + 1, later than that and below c. The verifier then accepts two
  made-up landings with a recovery between them. The rollback returns to the last trusted landing, a
  new recovery follows, and the next generation lands. One Bridge message waits for a retry from
  before the failure and still completes, one must be proven again, and one was paid against a
  made-up root and stays paid.

- [`Accountability`](EtnaModel/Accountability.lean) states accountable finality (section 1,
  "Finality" and "Slashing scope"). What a double sign costs depends on who signs:

  - `same_round_double_sign`: two commits that pass `validCommit` for one member list at one height
    and round under one chain id, for different block ids, share signers with more than a third of
    the power. Each common signer has two counted precommits that form STAKE-4.1-32's vote pair,
    with the height and the round in the rule's ranges.
  - `conflicting_landings_implicate_third`: two runs of accepted landings from the generation origin
    that land different blocks at one height agree on the signing set at the lowest such height. Any
    two commits that cover the two blocks there share signers with more than a third of that set's
    power. When the two commits share height and round, each common signer double signed in one
    round. Otherwise the overlap alone does not show which of them are at fault: an honest validator
    that precommitted one block in round 0 may unlock on a later polka and precommit another block
    in round 1. STAKE-4.1-32 slashes only a same-round pair. Conflicts are by Comet hash, which
    commits the EL hash only through the execution check of PROOF-6.2-20. That the runs never
    conflict while Byzantine power stays below a third is CometBFT's own safety, which is outside
    the model.
  - `conflicting_landings_slashable` joins the two results around it, for any two covering commits
    that the caller names. When a candidate signs the fork height and the two commits share a height
    and round, the members that signed both hold more than a third of the set's voting power, as the
    snapshot recorded it. Until U plus the evidence window past the fork, a report of any double
    sign by one of their keys, in a call that is not reentrant, takes all the principal its bond
    still holds, which earlier penalties can have brought to zero. This holds for every ledger that
    left the landed snapshot words. The regression applies it to two such ledgers that hold
    different principal.
  - `candidate_double_sign_slashable` traces a member chosen at d to its seated bond at the last
    full store F. The call history through d must have nondecreasing heights. The stored power is
    floor(effStake / vp_unit) at F, even if the bond has since left its seat. Since d < F + 128, the
    member can sign at d + 2 no later than exit + 129. Its bond stays unwithdrawn before d + 2 + U +
    EW. A valid same-round double-sign report in this window, in a call that is not reentrant, takes
    all remaining principal. The proof uses `withdrawalDelay ≥ U + 129 + EW` from `Config.valid`.
    Under back-pressure, every height at or above d + 2 + U has a checkpoint at or above d + 2.
    `double_sign_reported` carries the guest's vote pair to the contract's `doubleSign` lookup. The
    [signing regression](EtnaWitnesses/Accountability.lean) includes the member at exit + 129 and
    excludes it at exit + 130. Arithmetic uses `Nat`. Solidity overflow at the withdrawal deadline
    is outside this result.
  - `fallback_double_sign_unslashable`: a witness. A ledger reached from its empty state holds
    one seated bond below the anchor's threshold, so the fallback key set signs. Its keys double
    sign at one height and round, none has a registered bond, and `slashDoubleSign` reverts for
    evidence recovered to their addresses (COMM-4.3-8c, LIMIT-12-23).

  The premises are named definitions or hypotheses:

  - `SetHashBinds` over the sets that the two runs read, one key list that both runs open for the
    origin's fallback key hash, and the guest's post-state opening, as in `landed_run_covered`.
  - `LedgerAt`: one unbroken history of calls leads from the empty ledger to the state after the
    block start of d, and the calls up to the report continue it. A governance recovery at c
    discards every L2 block above c, with the registrations and exits in it. A bond registered
    above c is then gone, and an exit there can come earlier on the new chain, so these results do
    not cross a recovery below d (RECOV-8-59, LIMIT-12-25).
  - For `conflicting_landings_slashable`, the landed deciding block carries the snapshot words that
    the ledger's block start left. Execution soundness discharges it for the chain's own ledger.
  - `CanonicalRegistration`: the registration adapter accepts only canonical keys whose ckAddr
    is the address of the key (STAKE-4.1-6, STAKE-4.1-8, STAKE-4.1-10).
  - `TakesAll`: the slash succeeds when the token makes the payments that this call orders.
  - `Config.valid`: the deployment check of `withdrawalDelay` (PARAM-11-11).
  - `ReportsVotes`, a nonzero address and a generation not past the ledger's: the reporter,
    appendix A's encoding and `ecrecover` discharge them. `double_sign_reported` and
    `conflicting_landings_slashable` take them.

  `Settlement` models the verifier-failure rollback (section 8) of the Inbox. Its effect on the
  staking ledger is outside the model, and the evidence window is a parameter, not a mechanism. At
  exit + `withdrawalDelay` the owner's withdraw can come before a report in the same block, so the
  window is half-open. Regressions run one fixture per case. They slash at the last guaranteed
  block, reject a report one block later after the withdraw, reject a cross-round pair and show
  every premise satisfiable. [Recovery regressions](EtnaWitnesses/Accountability.lean) show a
  governance recovery that drops a registration and one that lets a bond exit earlier. They also
  compare two restarts that discard a slash above the checkpoint. Only the bond without a prior
  forfeiture can be forfeited on the new chain. The id of a dropped registration goes to the next
  bond, and an unexpired forfeiture of the dropped bond then hits that one (STAKE-4.1-13a,
  RECOV-8-34).

- [`ValidatorState`](EtnaModel/ValidatorState.lean) keeps the three validator sets of stock
  CometBFT v0.40.1 over keys, addresses and powers. `update` applies FinalizeBlock's list. It
  refuses two updates of one address, an unknown removal, an empty result, a total above MAX and
  a value outside its width. The updates that H returns first sign H + 2. Proposer priorities
  and the stored proposer belong to CometBFT and are outside the model.

Cryptographic authentication, EVM execution, receipt encoding and refinement to the contracts,
client or proof guests remain external. Bridge fees, quotas and recall, the switching
multisig's origin latch and its subsequent node and guest checks are outside the models. The current
specification treats unbacked L2 TAIKO and false landings separately. An accepted landing can
still permit an unbacked token withdrawal through the bridge.

## Minimum stake

- STAKE-4.1-40a allows one outstanding update across governance routes. The [L2
  delegate](../../protocol/contracts/layer2/governance/DelegateController.sol) reads the first eight
  bytes of the decoded `onMessageInvocation(bytes)` argument. An execution ID of zero skips
  sequencing and leaves `lastExecutionId` unchanged. The [proposal
  builder](../../protocol/script/layer1/governance/BuildProposal.sol) wraps this argument in ABI
  calldata. The [ledger tests](EtnaWitnesses/L2Staking.lean) show why the DAO must serialize
  updates. Reversing two calls changes the final value. A timeout, a failed delivery or a replayable
  execution discarded by recovery leaves a message outstanding. A finalized retry resolves that
  message alone. The DAO must also rule out dispatch under the same authorization, even if no
  messages are in flight.
- A successful first block-start call resets misses (RECOV-8-59, LIMIT-12-36). The [restart
  case](EtnaWitnesses/L2Staking.lean) shows a discarded raise executing again in that block and
  releasing a seat with zero misses and unchanged principal.

## Cut ABI and Keccak assumptions

`cutLeafPreimage` encodes the height, EL hash and Comet hash as three ABI words (ENC-A-29).
`hashCut` applies Keccak once to the ordered, packed interior leaf hashes (ENC-A-30).
An empty range of interior leaves hashes the empty byte string. The 15-word statement binds
the generation and both endpoints (ENC-A-35). The reference header hash commits its number.
The tag, L1 chain ID, Inbox address and config hash are fixed inputs to the statement adapter.

`landingCutBinding_of_keccak` derives `LandingCutBinding` from the injectivity of bounded encodings
and two premises about one landing. `CutEncodingMatches` identifies the hash adapters with the
specified encodings. `CutKeccakBinding` says that the frontier leaf and the packed list that the
landing submits do not collide with those of the segment that certifies it. Keccak itself remains
external. [Encoding regressions](EtnaWitnesses/CutEncoding.lean) check three-word leaves, an empty
list and the order and width of two packed leaves.

## Specification coverage

In [`spec-coverage.json`](spec-coverage.json), `evidence` links a rule to the theorems that reach it
and says how far they go. A `partial` rule has a theorem that derives a general property of it. The
theorems of a `supporting` rule only restate a guard or a projection of the model. A `reason` is a
summary, and the theorem itself lists every premise. Most binding rules have no evidence, and the
page counts them. `claims` links each headline statement to its theorem and to the `boundaries` that
it assumes.

`textHash` is the SHA-256 of the rule's text in `SPEC.md`. When the text changes, `check.py`
names the rule and prints the new hash. Check that the reason and the theorems still fit the new
text, then update the entry. A change to a rule without evidence needs no edit here.

## Headline statements

[`../scripts/statement_gate.py`](../scripts/statement_gate.py) guards the headline statements:

- `lock` keeps `statements.lock.json`, a SHA-256 of the exported statements and every definition
  they use. It changes when a model edit changes what a headline theorem means.
- `compare` runs `lake comparator` in CI on a pull request. The base branch's headline theorems must
  exist with the same statements, use only the standard axioms and pass Lean's kernel. A changed
  statement passes only with a changed lock, which needs code-owner review.

## Verification

The package uses Lean 4.35.0 with Init and Std only, but `EtnaVectors` also imports
`Lean.Data.Json`. `scripts/gate.sh` runs every check:

- `check.py` runs before the build. It rejects words that run code while Lean elaborates, change
  what a statement reads as or skip a proof. It also checks the import graph, the build settings
  and the evidence for the specification.
- `lake build` compiles the libraries. The witnesses are no default target, because `lake check`
  replays those in five more kernels.
- The page of statements is written, which fails when a name in `spec-coverage.json` or a link on
  the page leads nowhere.
- The statement lock and the vectors equal a fresh run. After a change, rewrite them:

  ```sh
  python3 ../scripts/statement_gate.py lock . --write
  lake exe etna-vectors --write ../../../testdata/etna_current_conformance
  ```

- The model agrees with the shared vectors:
  `lake exe etna-vectors --check ../../../testdata/etna_vectors/vectors.json`.
- `Audit.lean` checks that every declaration uses only the standard axioms, that the model and the
  statements hold no proofs, and that each headline theorem has exactly its statement as its type.
- `leanchecker` replays each library in Lean's kernel.

`etna-formal` (`.github/workflows/formal--etna.yml`) runs the gate and `compare` on each pull
request that touches the package, the shared scripts or either set of vectors. `etna-formal-full`
(`formal--etna-full.yml`) replays the project with independent kernels (`lake check --paranoid`) and
checks the evidence against the current specification. It runs nightly, on manual dispatch, and on
pushes to main and pull requests labelled `formal-full` that touch the package, the shared scripts
or either set of vectors.
