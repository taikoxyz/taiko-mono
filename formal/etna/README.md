# Etna design verification

Lean 4 models and proofs of the Etna design. The authorities are `SPEC.md`, `ACCEPTANCE.md`,
`ANCHORLESS.md` and `SWITCH.md` under `packages/protocol/docs/etna` at
[the #22425 main merge, `e740a4f64`](https://github.com/taikoxyz/taiko-mono/commit/e740a4f64ca7d30d7119142cc520184440537470).
[`current-coverage.json`](current-coverage.json) pins their bytes and the reviewed rule
evidence; [the rule coverage report](reports/current-rule-coverage.md) is generated from it.

**No end-to-end theorem for the current design exists yet.** The proofs cover decoded
transitions, their local properties, the landing proof's committee chain over consecutive
landings and, under named premises, a governance recovery that lands again. An end-to-end
landing, forced-inclusion, checkpoint or fund-safety theorem over the complete L2 staking design
remains open.

## Libraries

- `EtnaModel`: definitions, structures and transitions; no theorems.
- `EtnaProofs`: theorems about the model, each listed in
  [`manifests/design.json`](manifests/design.json) with its exact type, role and clause edges.
- `EtnaVectors`: `lake exe etna-vectors` writes the conformance vectors in
  `testdata/etna_current_conformance`.

## Models

- [`L2Staking`](EtnaModel/L2Staking.lean) models immediate seat admission and exit, delayed
  withdrawal, double-sign slashing and DAO forfeiture. Block start counts consecutive misses,
  deducts a penalty at each positive multiple of `missLimit`, releases seats at
  `missReleaseLimit` and snapshots the remaining seats. Regression cases cover release with
  and without a penalty, as well as a top-up that restores a seat while one is vacant and
  reverts while all seats are held. The deployment check accepts the reference minimum of
  1,000,000 TAIKO without a total-supply admission floor. Decoded vote identities distinguish
  empty hashes from present zero hashes.
  Token calls and canonical vote encoding and verification are execution adapters.
- [`PerBlockCommittee`](EtnaModel/PerBlockCommittee.lean) decodes the 29-byte header field
  and the parent LastCommit miss bitmap. It validates all 128 candidate seat records, reads
  the full snapshot height and selects either the candidate or the L1 fallback. The uint256
  maximum forces fallback independently of L2 stake. The origin's fallback signs the first two
  blocks, and block H determines the signers of H+2.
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
  the statement hash. Hashing, the statement encoding and the verifier are adapters. From every
  Inbox state that the start write and the modeled calls reach, the owner's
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
    their guests discharges it. It is stated for the fund-safety phase; no theorem uses it yet.
  - `FallbackSigns`: more than 2/3 of the origin's fallback keys sign c + 1. The holders of
    those keys, running stock CometBFT from the generation's genesis, discharge it.
  - `ExecutionLive`: a valid block c + 1 exists that consumes at most the next queued FI entry.
    The L2 execution layer and proposers discharge it.
  - `L1Live`: the reference block is past, readable and holds the origin record, and the
    transaction carries 1 to 6 blobs. L1 and the lander discharge it.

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
  proof. Over every call sequence, a message left `RETRIABLE` or `DONE` was verified against
  the root resolved when it was processed, so voiding a checkpoint later does not revoke it.

- [`ValidatorState`](EtnaModel/ValidatorState.lean) is the CometBFT v0.40.0 validator-state
  arithmetic the app commits in `app_hash`; see [the validator-state report](reports/validator-state.md).
- [`Forced`](EtnaModel/Forced.lean) is a forced-inclusion queue step. Its two lemmas cite no
  clause (`UNSOURCED` in `scripts/check_spec_coverage.py`).

Cryptographic authentication, block-start gas and receipts, and refinement to the contracts,
client or proof guests remain external. Bridge fees, quotas, recall and rollback, the switching
multisig's origin latch and its subsequent node and guest checks are outside the models. The current
specification treats unbacked L2 TAIKO and false landings separately. An accepted landing can
still permit an unbacked token withdrawal through the bridge.

## Coverage

The clause inventory is **24 partial / 602 deferred** clauses. The rule map has **30 partial /
26 supporting / 539 deferred** binding rules, 47 deferred assumption and limitation rows and
101 retired IDs. A `partial` edge is narrow property or constant evidence, never proof of the
whole rule; `supporting` theorems are guards that fail Rule P or are not derived. Two claims in
`current-coverage.json` rest on property theorems: the miss bitmap decoding and the overlap of
two commits that pass the guest's check.

## Review surface

`review-surface.lock.json` records a SHA-256 of the kernel terms of every constant that the
model roots in `scripts/review_surface.py` and the manifest's sourced theorem statements use
(771 at this revision), but no proof. `python3 scripts/review_surface.py --check` fails if the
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
