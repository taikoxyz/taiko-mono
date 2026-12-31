import EtnaModel.Accountability

namespace Etna.Design.Statements
open PerBlockCommittee PerBlockGuest LandingSegment Accountability
open L2Staking (Bond bondForKey runCalls paidOut)

/-- Two commits that pass the guest's check for one member list at one height and round under one
chain id, for different block ids, share signing members that hold more than a third of its voting
power. Each of them has two counted precommits, one in each commit: the vote pair STAKE-4.1-32
accepts. -/
def SameRoundDoubleSign : Prop :=
  ∀ {rules : Rules} {verify : VerifyVote} {chainId : String} {height : Nat}
      {firstHash secondHash : Hash} {members : List Member} {first second : Commit},
    validCommit rules verify chainId height firstHash members first = true →
    validCommit rules verify chainId height secondHash members second = true →
    first.round = second.round →
    first.blockId ≠ second.blockId →
    votingPower members < 3 * votingPower (commonSigners verify chainId members first second) ∧
    ∀ member ∈ commonSigners verify chainId members first second, member ∈ members ∧
      ∃ a ∈ first.votes, ∃ b ∈ second.votes, DoubleSign verify chainId member.key a b

/-- Members with more than a third of one signing set's power sign for both of two conflicting
landings (section 1, "Finality"). Take two runs of consecutive accepted landings from the generation
origin, under the premises of `landed_run_covered`, that land different blocks, by Comet hash, at
some height. The hash premise is about the sets of both runs together. Both runs open one key list,
`originKeys`, for the origin's fallback key hash. At the lowest such height `fork`, both runs give
the same signing set, `members`, up to the order of its list. Each run lands a block at or above its
fork block whose commit for `members` covers it. Take any such commit of each run. The members with
counted precommits in both hold more than a third of the set's power. When the two commits share a
height and round, each such member signed a same-round pair, the vote pair STAKE-4.1-32 slashes.
When they differ in height or round, the overlap alone does not show which of the common signers are
at fault: an honest validator that precommitted one block in round 0 may unlock on a later polka and
precommit another block in round 1. STAKE-4.1-32 slashes only a same-round pair. -/
def ConflictingLandingsImplicateThird : Prop :=
  ∀ {rules : BoundaryRules} {verify : VerifyVote} {chainId : String} {origin : GenerationOrigin}
      {originKeys : List Hash} {firstStart secondStart : Segment}
      {firstRun secondRun : List Segment} {first second : List SegmentBlock} {height : Nat},
    rules.SetHashBinds (setsRead rules origin originKeys
      ((firstStart :: firstRun) ++ secondStart :: secondRun)) →
    (∀ seg ∈ firstStart :: firstRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input) →
    (∀ seg ∈ secondStart :: secondRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input) →
    firstStart.checkpoint.height = origin.height →
    secondStart.checkpoint.height = origin.height →
    consecutive (firstStart :: firstRun) = true →
    consecutive (secondStart :: secondRun) = true →
    (∀ seg ∈ firstStart :: firstRun,
      acceptSegment rules verify chainId origin originKeys seg = true) →
    (∀ seg ∈ secondStart :: secondRun,
      acceptSegment rules verify chainId origin originKeys seg = true) →
    (firstStart :: firstRun).flatMap Segment.blocks = first →
    (secondStart :: secondRun).flatMap Segment.blocks = second →
    ConflictAt first second height →
    ∃ fork x y members,
      fork ≤ height ∧ ForkAt first second fork x y ∧
      signingSet rules.committee origin originKeys (landedInput first) fork = some members ∧
      Option.Rel List.Perm (some members)
        (signingSet rules.committee origin originKeys (landedInput second) fork) ∧
      (∃ commit, Certifies rules verify chainId members first x commit) ∧
      (∃ commit, Certifies rules verify chainId members second y commit) ∧
      ∀ firstCommit secondCommit,
        Certifies rules verify chainId members first x firstCommit →
        Certifies rules verify chainId members second y secondCommit →
        votingPower members <
          3 * votingPower (commonSigners verify chainId members firstCommit secondCommit) ∧
        (firstCommit.height = secondCommit.height → firstCommit.round = secondCommit.round →
          ∀ member ∈ commonSigners verify chainId members firstCommit secondCommit,
            ∃ a ∈ firstCommit.votes, ∃ b ∈ secondCommit.votes,
              DoubleSign verify chainId member.key a b)

/-- Candidate signers remain accountable even when the decision uses a retained snapshot. On one
ledger history (`LedgerAt`), each member held its seat at the last full store. It can sign through
exit + 129 at the latest. Before the signing height plus the unsettled limit and evidence window,
withdrawal cannot have succeeded. Valid evidence takes any principal left, if the call is not
reentrant and the token makes the payments of that slash (`TakesAll`). Registration and
back-pressure have their stated premises (STAKE-4.1-28a). `calls` continue that history, so the
result does not cross a governance recovery below `decided`. Such a recovery voids a registration
above its checkpoint, and on the new ledger the bond can exit earlier (RECOV-8-59, LIMIT-12-25). -/
def CandidateDoubleSignSlashable : Prop :=
  ∀ {adapters : L2Staking.Adapters} {address : Hash → Nat} {rules : Rules}
      {origin : GenerationOrigin} {originKeys : List Hash} {inputAt : Nat → Option DecisionInput}
      {unsettled evidenceWindow : Nat} {started : L2Staking.State} {decided : Nat} {anchor : Anchor}
      {fallbackKeys : List Hash} {members : List Member},
    CanonicalRegistration adapters address →
    LedgerAt adapters unsettled evidenceWindow decided started →
    origin.height < decided →
    inputAt decided =
      some ⟨L2StakingProtocol.snapshotWords started.snapshot, anchor, fallbackKeys⟩ →
    anchor.minTotalStake < limit256 ∧ anchor.fallbackKeysHash < limit256 →
    usableCandidate rules decided anchor.minTotalStake
      (L2StakingProtocol.snapshotWords started.snapshot) = some members →
    signingSet rules origin originKeys inputAt (decided + 2) = some members ∧
    (∀ checkpoint height, decided + 2 + unsettled ≤ height →
      L2StakingProtocol.withinUnsettled unsettled checkpoint height = true →
        decided + 2 ≤ checkpoint) ∧
    ∃ stored since, L2Staking.Reachable adapters stored ∧
      started = runCalls adapters stored since ∧
      stored.snapshot = L2Staking.buildSnapshot stored started.snapshot.lastFullStoreHeight ∧
      started.snapshot = { stored.snapshot with height := decided } ∧
      ∀ member ∈ members, 0 < member.power ∧
      ∃ id seat bond, bondForKey started (address member.key) = some id ∧
        L2Staking.bondInSeat stored seat = some id ∧ L2Staking.bondAt stored id = some bond ∧
        member.power = bond.effStake / stored.config.vpUnit ∧
        ∀ (calls : List (Nat × L2Staking.Call)) (report : L2Staking.Context),
          (∀ call ∈ calls, decided ≤ call.1 ∧ call.1 ≤ report.height) →
          report.height < decided + 2 + unsettled + evidenceWindow → report.entered = false →
          ∃ held, L2Staking.bondAt (runCalls adapters started calls) id = some held ∧
            held.withdrawn = false ∧
            decided + 2 ≤ held.exitHeight + L2Staking.storeInterval + 1 ∧
            bondForKey (runCalls adapters started calls) (address member.key) = some id ∧
            (0 < held.effStake → ∀ gen a b sigA sigB,
              L2Staking.doubleSign (runCalls adapters started calls) adapters gen a b sigA
                sigB = some id →
              TakesAll adapters (runCalls adapters started calls) report
                (.slashDoubleSign gen a b sigA sigB) id held.effStake)

/-- Accountable finality (section 1, "Finality" and "Slashing scope"), from the landings to the
stake. Take two runs of accepted landings as in `conflicting_landings_implicate_third`, and any
commit of each run that covers its fork block. Let the set that signs the fork height be a
candidate, and let the two commits share a height and round. The candidate was decided two blocks
below the fork, from the ledger after that block's start. Then the members that signed both commits
hold more than a third of the set's voting power. Each has a double sign in them, and until U plus
the evidence window past the fork a report of any double sign of its key takes all the principal its
bond still holds. The third counts the power that the snapshot recorded, not the principal left at
the report, which can be zero after earlier penalties. `calls` are the staking calls since that
block start, on either side of the fork.

`started` is any ledger whose snapshot words the landed deciding block carries, because two ledgers
can leave the same words and hold different principal. That the chain's own ledger left those words
is a premise about execution. Registration and the encoding of the reports have their stated
premises (`CanonicalRegistration`, `ReportsVotes`), the report is not reentrant, the token makes the
payments of the slash (`TakesAll`), and the commits' generation fits uint48. The slash needs the
signer's address to be nonzero and the commits' generation not to be past the ledger's. As in
`candidate_double_sign_slashable`, a governance recovery below the deciding block ends the ledger's
history and is not covered. -/
def ConflictingLandingsSlashable : Prop :=
  ∀ {rules : BoundaryRules} {verify : VerifyVote} {chainId : String} {origin : GenerationOrigin}
      {originKeys : List Hash} {firstStart secondStart : Segment}
      {firstRun secondRun : List Segment} {first second : List SegmentBlock}
      {adapters : L2Staking.Adapters} {address : Hash → Nat} {report : Vote → Report}
      {generation unsettled evidenceWindow : Nat} {height : Nat},
    rules.SetHashBinds (setsRead rules origin originKeys
      ((firstStart :: firstRun) ++ secondStart :: secondRun)) →
    (∀ seg ∈ firstStart :: firstRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input) →
    (∀ seg ∈ secondStart :: secondRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input) →
    firstStart.checkpoint.height = origin.height →
    secondStart.checkpoint.height = origin.height →
    consecutive (firstStart :: firstRun) = true →
    consecutive (secondStart :: secondRun) = true →
    (∀ seg ∈ firstStart :: firstRun,
      acceptSegment rules verify chainId origin originKeys seg = true) →
    (∀ seg ∈ secondStart :: secondRun,
      acceptSegment rules verify chainId origin originKeys seg = true) →
    (firstStart :: firstRun).flatMap Segment.blocks = first →
    (secondStart :: secondRun).flatMap Segment.blocks = second →
    CanonicalRegistration adapters address →
    ReportsVotes verify chainId generation address adapters.recoverVote report →
    generation < limit48 →
    ConflictAt first second height →
    ∃ fork x y members,
      fork ≤ height ∧ ForkAt first second fork x y ∧
      signingSet rules.committee origin originKeys (landedInput first) fork = some members ∧
      (∃ commit, Certifies rules verify chainId members first x commit) ∧
      (∃ commit, Certifies rules verify chainId members second y commit) ∧
      ∀ firstCommit secondCommit,
        Certifies rules verify chainId members first x firstCommit →
        Certifies rules verify chainId members second y secondCommit →
        votingPower members <
          3 * votingPower (commonSigners verify chainId members firstCommit secondCommit) ∧
        ∀ decided input, fork = decided + 2 → origin.height < decided →
          landedInput first decided = some input →
          (usableCandidate rules.committee decided input.anchor.minTotalStake
            input.snapshot).isSome →
          firstCommit.height = secondCommit.height → firstCommit.round = secondCommit.round →
          ∀ started, LedgerAt adapters unsettled evidenceWindow decided started →
            input.snapshot = L2StakingProtocol.snapshotWords started.snapshot →
            ∀ member ∈ commonSigners verify chainId members firstCommit secondCommit,
              address member.key ≠ 0 →
              (∃ a ∈ firstCommit.votes, ∃ b ∈ secondCommit.votes,
                DoubleSign verify chainId member.key a b) ∧
              ∀ a b, DoubleSign verify chainId member.key a b →
                ∀ (calls : List (Nat × L2Staking.Call)) (ctx : L2Staking.Context),
                  (∀ call ∈ calls, decided ≤ call.1 ∧ call.1 ≤ ctx.height) →
                  ctx.height < fork + unsettled + evidenceWindow → ctx.entered = false →
                  generation ≤ (runCalls adapters started calls).generation →
                  TakesPrincipal adapters (runCalls adapters started calls) ctx generation
                    (address member.key) (report a) (report b)

end Etna.Design.Statements
