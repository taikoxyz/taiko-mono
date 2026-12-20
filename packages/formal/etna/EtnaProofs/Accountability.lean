import EtnaModel.Accountability
import EtnaProofs.LandingSegment
import EtnaProofs.L2Staking

namespace Etna.Design.Accountability
open PerBlockCommittee PerBlockGuest LandingSegment

/-! ### Two commits for one signing set -/

/-- Two commits that pass the guest's check for one member list at one height and round, for
different block ids, share signing members that hold more than a third of its voting power.
Each of them has two counted precommits, one in each commit: the vote pair STAKE-4.1-32
accepts. -/
theorem same_round_double_sign {rules : Rules} {verify : VerifyVote} {chainId : String}
    {height : Nat} {firstHash secondHash : Hash} {members : List Member} {first second : Commit}
    (firstAccepted : validCommit rules verify chainId height firstHash members first = true)
    (secondAccepted : validCommit rules verify chainId height secondHash members second = true)
    (sameRound : first.round = second.round) (different : first.blockId ≠ second.blockId) :
    votingPower members < 3 * votingPower (commonSigners verify chainId members first second) ∧
    ∀ member ∈ commonSigners verify chainId members first second, member ∈ members ∧
      ∃ a ∈ first.votes, ∃ b ∈ second.votes, DoubleSign verify chainId member.key a b := by
  refine ⟨validCommits_overlap firstAccepted secondAccepted, fun member common ↦ ?_⟩
  have firstAt := (validCommit_quorum firstAccepted).1
  have secondAt := (validCommit_quorum secondAccepted).1
  obtain ⟨inFirst, b, bIn, bKey, bType, bHeight, bRound, bId, bOk⟩ :=
    (signingMembers_exact verify chainId _ second member).mp common
  obtain ⟨inMembers, a, aIn, aKey, aType, aHeight, aRound, aId, aOk⟩ :=
    (signingMembers_exact verify chainId _ first member).mp inFirst
  refine ⟨inMembers, a, aIn, b, bIn, aKey, bKey, Or.inr aType, aType.trans bType.symm,
    by omega, by omega, ?_, aOk, bOk⟩
  rw [aId, bId]
  exact fun same ↦ different (Option.some.inj same)

/-! ### Conflicting landings -/

/-- What `landed_run_chain` gives a list of landed blocks above `base`. -/
private def Chain (rules : BoundaryRules) (base : Nat) (blocks : List SegmentBlock) : Prop :=
  ∀ (index : Nat) (inRange : index < blocks.length),
    blocks[index].header.height = base + 1 + index ∧
    rules.openCometHeader blocks[index].cometHash = some blocks[index].header ∧
    ∀ (next : index + 1 < blocks.length),
      blocks[index + 1].header.lastBlockHash = some blocks[index].cometHash

private theorem chain_index {rules : BoundaryRules} {base : Nat} {blocks : List SegmentBlock}
    (chain : Chain rules base blocks) {blk : SegmentBlock} (landed : blk ∈ blocks) :
    ∃ index, ∃ inRange : index < blocks.length, blocks[index] = blk ∧
      blk.header.height = base + 1 + index := by
  obtain ⟨index, inRange, rfl⟩ := List.mem_iff_getElem.mp landed
  exact ⟨index, inRange, rfl, (chain index inRange).1⟩

/-- Two chains that agree on a block hash agree on every block hash below it. -/
private theorem chain_hashes_down {rules : BoundaryRules} {base : Nat}
    {first second : List SegmentBlock} (firstChain : Chain rules base first)
    (secondChain : Chain rules base second) :
    ∀ (gap index : Nat) (inFirst : index + gap < first.length)
      (inSecond : index + gap < second.length),
      first[index + gap].cometHash = second[index + gap].cometHash →
      first[index].cometHash = second[index].cometHash
  | 0, _, _, _, same => same
  | gap + 1, index, inFirst, inSecond, same => by
    have upper := chain_hashes_down firstChain secondChain gap (index + 1) (by omega) (by omega)
      (by simpa only [Nat.add_assoc, Nat.add_comm 1 gap] using same)
    have firstOpens := (firstChain (index + 1) (by omega)).2.1
    have secondOpens := (secondChain (index + 1) (by omega)).2.1
    rw [upper, secondOpens] at firstOpens
    have firstLink := (firstChain index (by omega)).2.2 (by omega)
    have secondLink := (secondChain index (by omega)).2.2 (by omega)
    rw [← Option.some.inj firstOpens, secondLink] at firstLink
    exact (Option.some.inj firstLink).symm

/-- The lowest conflicting height exists below any conflicting height. -/
private theorem least_conflict {first second : List SegmentBlock} (height : Nat)
    (conflict : ConflictAt first second height) :
    ∃ fork ≤ height, ConflictAt first second fork ∧
      ∀ lower < fork, ¬ ConflictAt first second lower := by
  induction height using Nat.strongRecOn with
  | ind height ih =>
    by_cases earlier : ∃ lower < height, ConflictAt first second lower
    · obtain ⟨lower, below, atLower⟩ := earlier
      obtain ⟨fork, atMost, rest⟩ := ih lower below atLower
      exact ⟨fork, by omega, rest⟩
    · exact ⟨height, Nat.le_refl _, conflict, fun lower below atLower ↦
        earlier ⟨lower, below, atLower⟩⟩

private theorem unitPower_sum (keys : List Hash) :
    ((keys.map fun key ↦ (⟨key, 1⟩ : Member)).map Member.power).sum = keys.length := by
  induction keys with
  | nil => rfl
  | cons _ _ ih => simp only [List.map_cons, List.sum_cons, List.length_cons, ih]; omega

private theorem fallback_valid {rules : Rules} {expectedHash : Hash} {keys : List Hash}
    {members : List Member} (selected : fallback rules expectedHash keys = some members) :
    validMembers rules members = true := by
  unfold fallback at selected
  split at selected
  next checks =>
    cases Option.some.inj selected
    obtain ⟨-, -, keysOk⟩ := checks
    simp only [validFallbackKeys, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
      at keysOk
    obtain ⟨⟨nonempty, short, ascending⟩, validKeys⟩ := keysOk
    have bound : seatCount ≤ maxPower := by decide
    simp only [validMembers, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
    refine ⟨⟨by simpa using nonempty, by simpa using short, ?_, ?_⟩, ?_⟩
    · rw [List.map_map, show (Member.key ∘ fun key ↦ (⟨key, 1⟩ : Member)) = id from rfl,
        List.map_id]
      exact ascending.imp Nat.ne_of_lt
    · rw [unitPower_sum]; omega
    · intro member listed
      obtain ⟨key, keyListed, rfl⟩ := List.mem_map.mp listed
      simp [validKeys key keyListed]
  next => contradiction

private theorem signingSet_valid {rules : Rules} {origin : GenerationOrigin}
    {originKeys : List Hash} {inputAt : Nat → Option DecisionInput} {height : Nat}
    {members : List Member} (selected : signingSet rules origin originKeys inputAt height = some members) :
    validMembers rules members = true := by
  unfold signingSet at selected
  split at selected
  · contradiction
  · split at selected
    · exact fallback_valid selected
    · obtain ⟨input, -, decided⟩ := Option.bind_eq_some_iff.mp selected
      unfold decision at decided
      split at decided
      · split at decided
        next candidate =>
          cases Option.some.inj decided
          exact (usableCandidate_requirements candidate).2.2.2.2.2
        next => exact fallback_valid decided
      · contradiction

/-- `validCommit` depends on the signing set, not on the order of its list. -/
private theorem validCommit_of_same {rules : Rules} {verify : VerifyVote} {chainId : String}
    {height : Nat} {hash : Hash} {members others : List Member} {commit : Commit}
    (valid : validMembers rules members = true) (same : sameSigningSet members others = true)
    (accepted : validCommit rules verify chainId height hash others commit = true) :
    validCommit rules verify chainId height hash members commit = true := by
  have othersValid : validMembers rules others = true := by
    simp only [validCommit, Bool.and_eq_true] at accepted
    exact accepted.1.1
  have nodup : ∀ list : List Member, validMembers rules list = true → list.Nodup := by
    intro list listValid
    simp only [validMembers, Bool.and_eq_true, decide_eq_true_eq] at listValid
    exact (List.pairwise_map.mp listValid.1.2.2.1).imp fun ne equal ↦
      ne (congrArg Member.key equal)
  have perm : members.Perm others :=
    (List.perm_ext_iff_of_nodup (nodup _ valid) (nodup _ othersValid)).mpr
      ((sameSigningSet_iff _ _).mp same)
  have total : votingPower members = votingPower others := (perm.map Member.power).sum_nat
  have signers : votingPower (signingMembers verify chainId members commit) =
      votingPower (signingMembers verify chainId others commit) :=
    ((perm.filter fun member : Member ↦ commit.votes.any fun vote ↦
      vote.key == member.key && counts verify chainId commit vote).map Member.power).sum_nat
  simp only [validCommit, Bool.and_eq_true, decide_eq_true_eq] at accepted ⊢
  rw [total, signers]
  exact ⟨⟨valid, accepted.1.2⟩, accepted.2⟩

/-- Two landed block lists that each form a hash chain from the origin, each block covered as
`landed_run_covered` covers it, conflict at a lowest height where their sets agree. -/
private theorem fork_implicates {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {first second : List SegmentBlock}
    (setHashInjective : ∀ members others, validMembers rules.committee members = true →
      validMembers rules.committee others = true →
      rules.hashValidatorSet members = rules.hashValidatorSet others → members = others)
    (firstChain : Chain rules origin.height first) (secondChain : Chain rules origin.height second)
    (firstCovered : ∀ blk ∈ first, coveredByCommit rules verify chainId
      (signingSet rules.committee origin originKeys (landedInput first)) first blk)
    (secondCovered : ∀ blk ∈ second, coveredByCommit rules verify chainId
      (signingSet rules.committee origin originKeys (landedInput second)) second blk)
    {height : Nat} (conflict : ConflictAt first second height) :
    ∃ fork x y members firstCommit secondCommit,
      fork ≤ height ∧ ForkAt first second fork x y ∧
      signingSet rules.committee origin originKeys (landedInput first) fork = some members ∧
      signingSet rules.committee origin originKeys (landedInput second) fork = some members ∧
      Certifies rules verify chainId members first x firstCommit ∧
      Certifies rules verify chainId members second y secondCommit ∧
      votingPower members <
        3 * votingPower (commonSigners verify chainId members firstCommit secondCommit) ∧
      (firstCommit.height = secondCommit.height → firstCommit.round = secondCommit.round →
        ∀ member ∈ commonSigners verify chainId members firstCommit secondCommit,
          ∃ a ∈ firstCommit.votes, ∃ b ∈ secondCommit.votes,
            DoubleSign verify chainId member.key a b) := by
  obtain ⟨fork, atMost, ⟨x, xIn, y, yIn, xAt, yAt, differ⟩, least⟩ :=
    least_conflict height conflict
  obtain ⟨index, xRange, xIs, xHeight⟩ := chain_index firstChain xIn
  obtain ⟨other, yRange, yIs, yHeight⟩ := chain_index secondChain yIn
  have sameIndex : other = index := by omega
  subst other
  obtain ⟨⟨members, -, atFirst, -, -, -⟩, signedA, signedAIn, signersA, firstCommit, lowerA,
    -, opensA, hasA, validA, constantA, linksA⟩ := firstCovered x xIn
  obtain ⟨⟨others, -, atSecond, -, -, -⟩, signedB, signedBIn, signersB, secondCommit, lowerB,
    -, opensB, hasB, validB, constantB, linksB⟩ := secondCovered y yIn
  rw [xAt] at atFirst
  rw [yAt] at atSecond
  -- The sets that sign the fork height agree: at o + 1 both are the origin's fallback set,
  -- and above it the shared parent's next-validators hash commits both.
  have sameSets : members = others := by
    cases index with
    | zero =>
      have firstTwo := (signingSet_first_two rules.committee origin originKeys
        (landedInput first)).1
      have secondTwo := (signingSet_first_two rules.committee origin originKeys
        (landedInput second)).1
      rw [show fork = origin.height + 1 by omega] at atFirst atSecond
      rw [firstTwo] at atFirst
      rw [secondTwo, atFirst] at atSecond
      exact Option.some.inj atSecond
    | succ parent =>
      have parentAt := (firstChain parent (by omega)).1
      have parentBAt := (secondChain parent (by omega)).1
      have parentHash : first[parent].cometHash = second[parent].cometHash := by
        refine Classical.byContradiction fun distinct ↦ least (fork - 1) (by omega) ?_
        exact ⟨first[parent], List.getElem_mem _, second[parent], List.getElem_mem _,
          by omega, by omega, distinct⟩
      have firstOpens := (firstChain parent (by omega)).2.1
      have secondOpens := (secondChain parent (by omega)).2.1
      rw [parentHash, secondOpens] at firstOpens
      have sameHeader := Option.some.inj firstOpens
      obtain ⟨⟨-, nextA, -, nextAAt, -, nextAHash⟩, -⟩ :=
        firstCovered first[parent] (List.getElem_mem _)
      obtain ⟨⟨-, nextB, -, nextBAt, -, nextBHash⟩, -⟩ :=
        secondCovered second[parent] (List.getElem_mem _)
      rw [show first[parent].header.height + 1 = fork by omega, atFirst,
        Option.some.injEq] at nextAAt
      rw [show second[parent].header.height + 1 = fork by omega, atSecond,
        Option.some.injEq] at nextBAt
      subst nextA nextB
      rw [sameHeader, nextAHash] at nextBHash
      exact setHashInjective _ _ (signingSet_valid atFirst) (signingSet_valid atSecond) nextBHash
  subst others
  have membersValid := signingSet_valid atFirst
  obtain ⟨firstSet, firstSetAt, firstSame⟩ := constantA fork (by omega) (by omega)
  obtain ⟨secondSet, secondSetAt, secondSame⟩ := constantB fork (by omega) (by omega)
  rw [atFirst, Option.some.injEq] at firstSetAt
  rw [atSecond, Option.some.injEq] at secondSetAt
  subst firstSet secondSet
  have firstValid := validCommit_of_same membersValid firstSame validA
  have secondValid := validCommit_of_same membersValid secondSame validB
  refine ⟨fork, x, y, members, firstCommit, secondCommit, atMost,
    ⟨xIn, yIn, xAt, yAt, differ, least⟩, atFirst, atSecond,
    ⟨signedA, signedAIn, lowerA, opensA, hasA, firstValid, linksA⟩,
    ⟨signedB, signedBIn, lowerB, opensB, hasB, secondValid, linksB⟩,
    validCommits_overlap firstValid secondValid, fun sameHeight sameRound ↦ ?_⟩
  -- Commits of one height on the two sides sign different blocks: the hash chains below
  -- them would otherwise meet at the fork.
  obtain ⟨firstAt, firstHashIs, -, -⟩ := validCommit_quorum firstValid
  obtain ⟨secondAt, secondHashIs, -, -⟩ := validCommit_quorum secondValid
  obtain ⟨signedIndex, signedARange, signedAIs, signedAHeight⟩ := chain_index firstChain signedAIn
  obtain ⟨signedOther, signedBRange, signedBIs, signedBHeight⟩ :=
    chain_index secondChain signedBIn
  have signedSame : signedOther = signedIndex := by omega
  subst signedOther
  obtain ⟨gap, rfl⟩ := Nat.exists_eq_add_of_le (show index ≤ signedIndex by omega)
  have different : firstCommit.blockId ≠ secondCommit.blockId := by
    intro equal
    have hashes : first[index + gap].cometHash = second[index + gap].cometHash := by
      rw [signedAIs, signedBIs, ← firstHashIs, ← secondHashIs, equal]
    have down := chain_hashes_down firstChain secondChain gap index signedARange signedBRange
      hashes
    rw [xIs, yIs] at down
    exact differ down
  rw [firstAt, secondAt] at sameHeight
  rw [← sameHeight] at secondValid
  exact fun member common ↦
    ((same_round_double_sign firstValid secondValid sameRound different).2 member common).2

/-- Conflicting landings implicate a third of one signing set (section 1, "Finality"). Take two
runs of consecutive accepted landings from the generation origin, under the premises of
`landed_run_covered`, that land different blocks, by Comet hash, at some height. At the lowest
such height `fork`, both runs give the same signing set `members`, and each run lands a block at
or above its fork block whose commit for `members` covers it. The members with counted precommits
in both commits hold more than a third of the set's power. When the two commits share a height
and round, each such member signed a same-round pair, the vote pair STAKE-4.1-32 slashes. When
they differ in height or round, this is the cross-height or cross-round case: the two commits
attribute the common signers, but STAKE-4.1-32 slashes only a same-round pair. -/
theorem conflicting_landings_implicate_third {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash}
    {firstStart secondStart : Segment} {firstRun secondRun : List Segment}
    {first second : List SegmentBlock}
    (setHashInjective : ∀ members others, validMembers rules.committee members = true →
      validMembers rules.committee others = true →
      rules.hashValidatorSet members = rules.hashValidatorSet others → members = others)
    (firstOpening : ∀ seg ∈ firstStart :: firstRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (secondOpening : ∀ seg ∈ secondStart :: secondRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (firstFromOrigin : firstStart.checkpoint.height = origin.height)
    (secondFromOrigin : secondStart.checkpoint.height = origin.height)
    (firstChained : consecutive (firstStart :: firstRun) = true)
    (secondChained : consecutive (secondStart :: secondRun) = true)
    (firstAccepted : ∀ seg ∈ firstStart :: firstRun,
      acceptSegment rules verify chainId origin originKeys seg = true)
    (secondAccepted : ∀ seg ∈ secondStart :: secondRun,
      acceptSegment rules verify chainId origin originKeys seg = true)
    (firstLanded : (firstStart :: firstRun).flatMap Segment.blocks = first)
    (secondLanded : (secondStart :: secondRun).flatMap Segment.blocks = second)
    {height : Nat} (conflict : ConflictAt first second height) :
    ∃ fork x y members firstCommit secondCommit,
      fork ≤ height ∧ ForkAt first second fork x y ∧
      signingSet rules.committee origin originKeys (landedInput first) fork = some members ∧
      signingSet rules.committee origin originKeys (landedInput second) fork = some members ∧
      Certifies rules verify chainId members first x firstCommit ∧
      Certifies rules verify chainId members second y secondCommit ∧
      votingPower members <
        3 * votingPower (commonSigners verify chainId members firstCommit secondCommit) ∧
      (firstCommit.height = secondCommit.height → firstCommit.round = secondCommit.round →
        ∀ member ∈ commonSigners verify chainId members firstCommit secondCommit,
          ∃ a ∈ firstCommit.votes, ∃ b ∈ secondCommit.votes,
            DoubleSign verify chainId member.key a b) := by
  subst firstLanded secondLanded
  exact fork_implicates setHashInjective
    (landed_run_chain setHashInjective firstOpening firstFromOrigin firstChained firstAccepted)
    (landed_run_chain setHashInjective secondOpening secondFromOrigin secondChained
      secondAccepted)
    (fun _ landed ↦ landed_run_covered setHashInjective firstOpening firstFromOrigin firstChained
      firstAccepted landed)
    (fun _ landed ↦ landed_run_covered setHashInjective secondOpening secondFromOrigin
      secondChained secondAccepted landed)
    conflict

/-- The power of a sublist whose members all pass `keep` is at most the power that passes it. -/
private theorem power_le_filter {keep : Member → Bool} :
    ∀ {sub members : List Member}, sub.Sublist members → (∀ member ∈ sub, keep member = true) →
      votingPower sub ≤ votingPower (members.filter keep)
  | _, _, .slnil, _ => Nat.le_refl _
  | _, head :: _, .cons _ below, kept => by
    have := power_le_filter below kept
    simp only [votingPower, List.filter_cons] at this ⊢
    split <;> (try simp only [List.map_cons, List.sum_cons]) <;> omega
  | _, head :: _, .cons_cons _ below, kept => by
    have := power_le_filter below fun member listed ↦ kept member (List.mem_cons_of_mem _ listed)
    simp only [votingPower, List.filter_cons, kept head List.mem_cons_self, ite_true,
      List.map_cons, List.sum_cons] at this ⊢
    omega

/-- Accepted landings agree (section 1, "Finality"). Take the premises of
`conflicting_landings_implicate_third`. Suppose every signing set the first run's blocks give has
Byzantine power below a third. Suppose also that honest members never precommit two blocks that
conflict at one height: no honest member has counted precommits both in a commit that covers a
block of one run and in a commit that covers a different block of the other run at the same
height. Then the two runs never land different blocks at one height. -/
theorem accepted_landings_agree {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash}
    {firstStart secondStart : Segment} {firstRun secondRun : List Segment}
    {first second : List SegmentBlock}
    (setHashInjective : ∀ members others, validMembers rules.committee members = true →
      validMembers rules.committee others = true →
      rules.hashValidatorSet members = rules.hashValidatorSet others → members = others)
    (firstOpening : ∀ seg ∈ firstStart :: firstRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (secondOpening : ∀ seg ∈ secondStart :: secondRun, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (firstFromOrigin : firstStart.checkpoint.height = origin.height)
    (secondFromOrigin : secondStart.checkpoint.height = origin.height)
    (firstChained : consecutive (firstStart :: firstRun) = true)
    (secondChained : consecutive (secondStart :: secondRun) = true)
    (firstAccepted : ∀ seg ∈ firstStart :: firstRun,
      acceptSegment rules verify chainId origin originKeys seg = true)
    (secondAccepted : ∀ seg ∈ secondStart :: secondRun,
      acceptSegment rules verify chainId origin originKeys seg = true)
    (firstLanded : (firstStart :: firstRun).flatMap Segment.blocks = first)
    (secondLanded : (secondStart :: secondRun).flatMap Segment.blocks = second)
    (byzantine : Hash → Bool)
    (belowThird : ∀ height members,
      signingSet rules.committee origin originKeys (landedInput first) height = some members →
        3 * votingPower (members.filter fun member ↦ byzantine member.key) < votingPower members)
    (honest : ∀ fork x y members firstCommit secondCommit, ForkAt first second fork x y →
      Certifies rules verify chainId members first x firstCommit →
      Certifies rules verify chainId members second y secondCommit →
      ∀ member ∈ commonSigners verify chainId members firstCommit secondCommit,
        byzantine member.key = true) :
    ∀ height, ¬ ConflictAt first second height := by
  intro height conflict
  obtain ⟨fork, x, y, members, firstCommit, secondCommit, -, forked, atFirst, -, firstCovers,
    secondCovers, overlap, -⟩ := conflicting_landings_implicate_third setHashInjective
      firstOpening secondOpening firstFromOrigin secondFromOrigin firstChained secondChained
      firstAccepted secondAccepted firstLanded secondLanded conflict
  have common : votingPower (commonSigners verify chainId members firstCommit secondCommit) ≤
      votingPower (members.filter fun member ↦ byzantine member.key) :=
    power_le_filter (List.filter_sublist.trans List.filter_sublist)
      (honest fork x y members firstCommit secondCommit forked firstCovers secondCovers)
  have bound := belowThird fork members atFirst
  omega

/-! ### The staking ledger -/

open L2Staking (Bond Key noExit bondForKey runCalls paidOut)

/-- One more call keeps a ledger reachable. -/
private theorem reachable_step {adapters : L2Staking.Adapters} {s : L2Staking.State}
    (reachable : L2Staking.Reachable adapters s) (call : Nat × L2Staking.Call) :
    L2Staking.Reachable adapters (L2Staking.applyCall adapters s call) := by
  obtain ⟨config, calls, rfl⟩ := reachable
  exact ⟨config, calls ++ [call],
    by simp only [runCalls, List.foldl_append, List.foldl_cons, List.foldl_nil]⟩

private theorem releaseSeat_bonds (s : L2Staking.State) (id : Nat) (bond : Bond) :
    (L2Staking.releaseSeat s id bond).bonds =
      s.bonds.setIfInBounds id { bond with seat := none } := by
  unfold L2Staking.releaseSeat
  split <;> rfl

private theorem mapM_mem {α β : Type} {f : α → Option β} :
    ∀ {xs : List α} {ys : List β}, xs.mapM f = some ys → ∀ y ∈ ys, ∃ x ∈ xs, f x = some y
  | [], ys, mapped, y, listed => by
    rw [List.mapM_nil] at mapped
    cases Option.some.inj mapped
    cases listed
  | x :: xs, ys, mapped, y, listed => by
    rw [List.mapM_cons] at mapped
    obtain ⟨head, headIs, mapped⟩ := Option.bind_eq_some_iff.mp mapped
    obtain ⟨tail, tailIs, mapped⟩ := Option.bind_eq_some_iff.mp mapped
    cases Option.some.inj mapped
    rcases List.mem_cons.mp listed with rfl | inTail
    · exact ⟨x, List.mem_cons_self, headIs⟩
    · obtain ⟨found, foundIn, decoded⟩ := mapM_mem tailIs y inTail
      exact ⟨found, List.mem_cons_of_mem _ foundIn, decoded⟩

private theorem decode_packed {ckPrefix x power : Nat} {member : Member} (small : ckPrefix < 2^8)
    (decodes : decodeSeat (packSnapshotSeat ckPrefix x power) = some member) :
    member = ⟨compressedKey ckPrefix x, power⟩ := by
  unfold decodeSeat packSnapshotSeat at decodes
  dsimp only at decodes
  split at decodes
  · cases Option.some.inj decodes
    have low : (ckPrefix + 2^8 * power) % 2^8 = ckPrefix := by omega
    have high : (ckPrefix + 2^8 * power) / 2^8 = power := by omega
    rw [low, high]
  · cases decodes

/-- A member of the candidate set decoded from a recorded snapshot is the key and power of a bond
in a live seat of the state the snapshot recorded. -/
private theorem candidate_member {rules : Rules} {s : L2Staking.State}
    {height recorded threshold : Nat} {members : List Member} {member : Member}
    (small : ∀ id bond, L2Staking.bondAt s id = some bond → bond.key.ckPrefix < 2^8)
    (candidate : usableCandidate rules height threshold
      (L2StakingProtocol.snapshotWords (L2Staking.buildSnapshot s recorded)) = some members)
    (listed : member ∈ members) :
    ∃ seat id bond, L2Staking.bondInSeat s seat = some id ∧ s.bonds[id]? = some bond ∧
      member.key = compressedKey bond.key.ckPrefix bond.key.ckX ∧
      member.power = bond.effStake / s.config.vpUnit := by
  unfold usableCandidate at candidate
  split at candidate
  · unfold candidateMembers at candidate
    split at candidate
    · cases candidate
    · obtain ⟨decoded, mapped, chosen⟩ := Option.bind_eq_some_iff.mp candidate
      split at chosen
      · cases Option.some.inj chosen
        obtain ⟨word, wordIn, decodes⟩ := mapM_mem mapped member listed
        obtain ⟨wordIn, nonzero⟩ := List.mem_filter.mp wordIn
        obtain ⟨slot, slotIn, rfl⟩ := List.mem_map.mp wordIn
        cases slot with
        | none => simp at nonzero
        | some record =>
          unfold L2Staking.buildSnapshot at slotIn
          dsimp only at slotIn
          rcases List.mem_append.mp slotIn with inRecords | inPadding
          · obtain ⟨bondSlot, bondSlotIn, recordIs⟩ := List.mem_map.mp inRecords
            obtain ⟨seat, -, rfl⟩ := List.mem_map.mp bondSlotIn
            obtain ⟨bond, bondIs, rfl⟩ := Option.map_eq_some_iff.mp recordIs
            obtain ⟨id, idIs, found⟩ := Option.bind_eq_some_iff.mp bondIs
            have found : s.bonds[id]? = some bond := found
            cases decode_packed (small id bond found) decodes
            exact ⟨seat, id, bond, idIs, found, rfl, rfl⟩
          · cases List.eq_of_mem_replicate inPadding
      · cases chosen
  · cases candidate

private theorem slash_succeeds {s : L2Staking.State} {adapters : L2Staking.Adapters}
    {ctx : L2Staking.Context} {id generation : Nat} {a b : L2Staking.Vote}
    {sigA sigB : Hash} {bond : Bond}
    (paysOut : PaysOut adapters) (notEntered : ctx.entered = false)
    (bounded : s.config.slashBountyBps < 10000) (found : s.bonds[id]? = some bond)
    (unwithdrawn : bond.withdrawn = false) (staked : 0 < bond.effStake)
    (evidence : L2Staking.doubleSign s adapters generation a b sigA sigB = some id) :
    ∃ result, L2Staking.execute s adapters ctx (.slashDoubleSign generation a b sigA sigB) =
      some result ∧
      (L2Staking.bondAt result.state id).map Bond.effStake = some 0 ∧
      paidOut result.transfers = bond.effStake := by
  have bountyLe : bond.effStake * s.config.slashBountyBps / 10000 ≤ bond.effStake :=
    Nat.div_le_of_le_mul (Nat.mul_comm 10000 bond.effStake ▸
      Nat.mul_le_mul_left _ (Nat.le_of_lt bounded))
  have pays := paysOut ((if bond.effStake * s.config.slashBountyBps / 10000 = 0 then []
      else [.pay ctx.caller (bond.effStake * s.config.slashBountyBps / 10000)]) ++
    [.pay s.config.slashSink (bond.effStake - bond.effStake * s.config.slashBountyBps / 10000)])
    (by
      intro transfer listed
      split at listed <;> simp only [List.nil_append, List.cons_append, List.mem_cons,
        List.not_mem_nil, or_false] at listed <;> (try rcases listed with rfl | rfl) <;>
        (try subst listed) <;> exact ⟨_, _, rfl⟩)
  simp only [L2Staking.execute, L2Staking.transact, L2Staking.bondAt, notEntered, found,
    unwithdrawn, staked, evidence, pays, Bool.false_eq_true, ite_false, Option.bind_eq_bind,
    Option.bind_some, and_self, ite_true, Bool.or_true, Option.pure_def, Option.some.injEq,
    exists_eq_left']
  refine ⟨?_, ?_⟩
  · rw [releaseSeat_bonds, Array.getElem?_setIfInBounds, ite_eq_left rfl,
      ite_eq_left (Array.getElem?_eq_some_iff.mp found).1]
    rfl
  · generalize bond.effStake * s.config.slashBountyBps / 10000 = bounty at bountyLe ⊢
    split <;> simp only [paidOut, List.nil_append, List.cons_append] <;> omega

/-- Through calls at heights from `decided` to `bound`, bond `id` of a reachable ledger keeps its
key and an exit at or after `decided`, and it is withdrawn only `delay` blocks or more after that
exit. -/
private theorem run_tracks {adapters : L2Staking.Adapters} {config : L2Staking.Config}
    {id decided bound : Nat} {key : Key} :
    ∀ (calls : List (Nat × L2Staking.Call)) (s : L2Staking.State),
      (∀ call ∈ calls, decided ≤ call.1 ∧ call.1 ≤ bound) →
      L2Staking.Reachable adapters s → s.config = config →
      (∃ held : Bond, L2Staking.bondAt s id = some held ∧ held.key = key ∧
        decided ≤ held.exitHeight ∧
        (held.withdrawn = true → held.exitHeight + config.withdrawalDelay ≤ bound)) →
      L2Staking.Reachable adapters (runCalls adapters s calls) ∧
        (runCalls adapters s calls).config = config ∧
        ∃ held : Bond, L2Staking.bondAt (runCalls adapters s calls) id = some held ∧
          held.key = key ∧ decided ≤ held.exitHeight ∧
          (held.withdrawn = true → held.exitHeight + config.withdrawalDelay ≤ bound)
  | [], _, _, reachable, configIs, tracked => ⟨reachable, configIs, tracked⟩
  | call :: rest, s, inRange, reachable, configIs,
      ⟨held, heldAt, heldKey, after, withdrawnLate⟩ => by
    obtain ⟨nextConfig, moved⟩ := L2Staking.reachable_call_bond_step reachable call
    obtain ⟨lower, upper⟩ := inRange call List.mem_cons_self
    obtain ⟨new, newAt, newKey, exit, -, -, -, withdrawnWhen⟩ := moved id held heldAt
    have lowered := Nat.min_le_left held.exitHeight call.1
    refine run_tracks rest (L2Staking.applyCall adapters s call)
      (fun other listed ↦ inRange other (List.mem_cons_of_mem _ listed))
      (reachable_step reachable call) (nextConfig.trans configIs)
      ⟨new, newAt, newKey.trans heldKey, ?_, fun withdrawn ↦ ?_⟩
    · have := Nat.le_min.mpr ⟨after, lower⟩
      rcases exit with same | moved <;> omega
    · rcases withdrawnWhen withdrawn with was | ⟨sameExit, late⟩
      · have := withdrawnLate was
        rcases exit with same | moved <;> omega
      · rw [configIs] at late
        omega

/-- The snapshot either records this call's live seats or retains the last store's data. -/
private theorem snapshot_step (adapters : L2Staking.Adapters) (s : L2Staking.State)
    (call : Nat × L2Staking.Call) :
    let next := L2Staking.applyCall adapters s call
    next.snapshot = L2Staking.buildSnapshot next call.1 ∨
      next.snapshot = { s.snapshot with height := next.snapshot.height } := by
  obtain ⟨height, call⟩ := call
  cases call with
  | blockStart generation bitmap success =>
    simp only [L2Staking.applyCall, L2Staking.callResult]
    cases started : L2Staking.blockStartTransition s height L2Staking.systemCaller
        generation bitmap success with
    | none => exact Or.inr rfl
    | some result =>
      obtain ⟨-, -, -, -, snapshot⟩ := L2Staking.successful_block_start_snapshot started
      split at snapshot
      · exact Or.inl snapshot.1
      · exact Or.inr (by simp only [Option.getD_some, snapshot])
  | transaction timestamp caller action =>
    simp only [L2Staking.applyCall, L2Staking.callResult]
    cases done : L2Staking.execute s adapters ⟨height, timestamp, caller, false⟩ action with
    | none => exact Or.inr rfl
    | some result =>
      have snapshot := (L2Staking.transaction_preserves_snapshot done).1
      exact Or.inr (by rw [Option.getD_some, snapshot])

/-- A nonzero full-store height identifies a reachable state whose live seats supplied the
records. The calls since that store cannot backdate an exit to a height before the store. -/
private def SnapshotSource (adapters : L2Staking.Adapters) (s : L2Staking.State)
    (bound : Nat) : Prop :=
  s.snapshot.lastFullStoreHeight ≠ 0 →
  ∃ stored calls, L2Staking.Reachable adapters stored ∧ stored.config = s.config ∧
    stored.snapshot = L2Staking.buildSnapshot stored s.snapshot.lastFullStoreHeight ∧
    s.snapshot = { stored.snapshot with height := s.snapshot.height } ∧
    s = runCalls adapters stored calls ∧ s.snapshot.lastFullStoreHeight ≤ bound ∧
    ∀ call ∈ calls, s.snapshot.lastFullStoreHeight ≤ call.1 ∧ call.1 ≤ bound

private theorem trace_snapshot {adapters : L2Staking.Adapters} {bound : Nat}
    (calls : List (Nat × L2Staking.Call)) (s : L2Staking.State)
    (reachable : L2Staking.Reachable adapters s) (source : SnapshotSource adapters s bound)
    (ordered : calls.Pairwise (fun a b ↦ a.1 ≤ b.1))
    (within : ∀ call ∈ calls, s.snapshot.lastFullStoreHeight ≤ call.1 ∧ call.1 ≤ bound) :
    SnapshotSource adapters (runCalls adapters s calls) bound := by
  induction calls generalizing s with
  | nil => exact source
  | cons call rest ih =>
    let next := L2Staking.applyCall adapters s call
    have nextReachable := reachable_step reachable call
    have range := within call List.mem_cons_self
    obtain ⟨later, sorted⟩ := List.pairwise_cons.mp ordered
    have step : next.snapshot.lastFullStoreHeight ≤ call.1 ∧
        SnapshotSource adapters next bound := by
      rcases snapshot_step adapters s call with fresh | retained
      · have same : next.snapshot.lastFullStoreHeight = call.1 := by
          rw [show next.snapshot = _ from fresh]; rfl
        exact ⟨Nat.le_of_eq same, fun _ ↦ ⟨next, [], nextReachable, rfl, by rw [same]; exact fresh,
          rfl, rfl, by rw [same]; exact range.2, fun _ h ↦ nomatch h⟩⟩
      · have same : next.snapshot.lastFullStoreHeight = s.snapshot.lastFullStoreHeight :=
          by rw [show next.snapshot = _ from retained]
        refine ⟨Nat.le_trans (Nat.le_of_eq same) range.1, fun nonzero ↦ ?_⟩
        obtain ⟨stored, suffix, reached, config, copied, kept, ran, upper, between⟩ :=
          source (same ▸ nonzero)
        refine ⟨stored, suffix ++ [call], reached, config.trans
          (L2Staking.reachable_call_bond_step reachable call).1.symm, same.symm ▸ copied,
          ?_, ?_, same.symm ▸ upper, fun other listed ↦ ?_⟩
        · exact retained.trans (by rw [kept])
        · simp only [next, runCalls, List.foldl_append, List.foldl_cons, List.foldl_nil]
          exact congrArg (fun t ↦ L2Staking.applyCall adapters t call) ran
        · rw [same]
          rcases List.mem_append.mp listed with prev | last
          · exact between other prev
          · exact List.mem_singleton.mp last ▸ range
    exact ih next nextReachable step.2 sorted fun other listed ↦
      ⟨Nat.le_trans step.1 (later other listed), (within other (List.mem_cons_of_mem _ listed)).2⟩

/-- Candidate signers remain accountable even when the decision uses a retained snapshot.
For a nondecreasing call history, each member held its seat at the last full store. It can
sign through exit + 129 at the latest. Before the signing height plus the unsettled limit
and evidence window, withdrawal cannot have succeeded. Valid evidence takes any principal left.
Registration, token payments and back-pressure have their stated premises (STAKE-4.1-28a). -/
theorem candidate_double_sign_slashable {adapters : L2Staking.Adapters} {address : Hash → Nat}
    {rules : Rules} {origin : GenerationOrigin} {originKeys : List Hash}
    {inputAt : Nat → Option DecisionInput} {unsettled evidenceWindow : Nat}
    {parent : L2Staking.State} {started : L2Staking.Result}
    {decided generation missBitmap : Nat} {anchor : Anchor} {fallbackKeys : List Hash}
    {members : List Member}
    (canonical : CanonicalRegistration adapters address) (paysOut : PaysOut adapters)
    (history : ∃ config calls, parent = runCalls adapters (L2Staking.State.empty config) calls ∧
      calls.Pairwise (fun a b ↦ a.1 ≤ b.1) ∧ ∀ call ∈ calls, call.1 ≤ decided)
    (deployed : parent.config.valid unsettled evidenceWindow = true)
    (blockStart : L2Staking.blockStartTransition parent decided L2Staking.systemCaller generation
      missBitmap true = some started)
    (afterOrigin : origin.height < decided)
    (opened : inputAt decided =
      some ⟨L2StakingProtocol.snapshotWords started.state.snapshot, anchor, fallbackKeys⟩)
    (anchorFits : anchor.minTotalStake < limit256 ∧ anchor.fallbackKeysHash < limit256)
    (candidate : usableCandidate rules decided anchor.minTotalStake
      (L2StakingProtocol.snapshotWords started.state.snapshot) = some members) :
    signingSet rules origin originKeys inputAt (decided + 2) = some members ∧
    (∀ checkpoint height, decided + 2 + unsettled ≤ height →
      L2StakingProtocol.withinUnsettled unsettled checkpoint height = true →
        decided + 2 ≤ checkpoint) ∧
    ∃ stored since, L2Staking.Reachable adapters stored ∧
      started.state = runCalls adapters stored since ∧
      stored.snapshot = L2Staking.buildSnapshot stored started.state.snapshot.lastFullStoreHeight ∧
      started.state.snapshot = { stored.snapshot with height := decided } ∧
      ∀ member ∈ members, 0 < member.power ∧
      ∃ id seat bond, bondForKey started.state (address member.key) = some id ∧
        L2Staking.bondInSeat stored seat = some id ∧ L2Staking.bondAt stored id = some bond ∧
        member.power = bond.effStake / stored.config.vpUnit ∧
        ∀ (calls : List (Nat × L2Staking.Call)) (report : L2Staking.Context),
          (∀ call ∈ calls, decided ≤ call.1 ∧ call.1 ≤ report.height) →
          report.height < decided + 2 + unsettled + evidenceWindow → report.entered = false →
          ∃ held, L2Staking.bondAt (runCalls adapters started.state calls) id = some held ∧
            held.withdrawn = false ∧
            decided + 2 ≤ held.exitHeight + L2Staking.storeInterval + 1 ∧
            bondForKey (runCalls adapters started.state calls) (address member.key) = some id ∧
            (0 < held.effStake → ∀ gen a b sigA sigB,
              L2Staking.doubleSign (runCalls adapters started.state calls) adapters gen a b sigA
                sigB = some id →
              ∃ result, L2Staking.execute (runCalls adapters started.state calls) adapters report
                  (.slashDoubleSign gen a b sigA sigB) = some result ∧
                (L2Staking.bondAt result.state id).map Bond.effStake = some 0 ∧
                paidOut result.transfers = held.effStake) := by
  obtain ⟨config, prior, built, ordered, before⟩ := history
  have reachable : L2Staking.Reachable adapters parent := ⟨config, prior, built⟩
  have startedIs : L2Staking.applyCall adapters parent
      (decided, .blockStart generation missBitmap true) = started.state := by
    simp only [L2Staking.applyCall, L2Staking.callResult, blockStart, Option.getD_some]
  have startedReachable : L2Staking.Reachable adapters started.state := by
    rw [← startedIs]
    exact reachable_step reachable _
  have startedConfig : started.state.config = parent.config := by
    rw [← startedIs]
    exact (L2Staking.reachable_call_bond_step reachable _).1
  obtain ⟨stamp, decidedFits, hasStore, age, -⟩ :=
    L2Staking.successful_block_start_snapshot blockStart
  have source : SnapshotSource adapters started.state decided := by
    let last : Nat × L2Staking.Call := (decided, .blockStart generation missBitmap true)
    have ran : runCalls adapters (L2Staking.State.empty config) (prior ++ [last]) =
        started.state := by
      simp only [runCalls, List.foldl_append, List.foldl_cons, List.foldl_nil]
      rw [← startedIs, built]
      rfl
    rw [← ran]
    refine trace_snapshot _ _ ⟨config, [], rfl⟩ (fun nonzero ↦ absurd rfl nonzero) ?_ ?_
    · rw [List.pairwise_append]
      refine ⟨ordered, List.pairwise_singleton _ _, fun call listed other atLast ↦ ?_⟩
      rw [List.mem_singleton.mp atLast]
      exact before call listed
    · intro call listed
      refine ⟨Nat.zero_le _, ?_⟩
      rcases List.mem_append.mp listed with earlier | atLast
      · exact before call earlier
      · rw [List.mem_singleton.mp atLast]
        exact Nat.le_refl _
  obtain ⟨stored, since, reached, configIs, copied, kept, ran, upper, between⟩ :=
    source (Nat.ne_of_gt (hasStore (by omega)))
  rw [stamp] at kept
  have bounds := deployed
  simp only [L2Staking.Config.valid, decide_eq_true_eq] at bounds
  refine ⟨?_, ?_, stored, since, reached, ran, copied, kept, fun member listed ↦ ?_⟩
  · rw [signingSet_at_hplus2 _ _ _ _ afterOrigin, opened]
    show decision rules decided (L2StakingProtocol.snapshotWords started.state.snapshot) anchor
      fallbackKeys = some members
    unfold decision
    rw [ite_eq_left ⟨decidedFits, anchorFits⟩, candidate]
  · intro checkpoint height late within
    simp only [L2StakingProtocol.withinUnsettled, Bool.and_eq_true, decide_eq_true_eq] at within
    omega
  have positive : member.power ≠ 0 := by
    have valid := (usableCandidate_requirements candidate).2.2.2.2.2
    simp only [validMembers, Bool.and_eq_true, List.all_eq_true] at valid
    have own := valid.2 member listed
    simp only [bne_iff_ne, ne_eq] at own
    exact own.1
  have atStore : usableCandidate rules decided anchor.minTotalStake
      (L2StakingProtocol.snapshotWords (L2Staking.buildSnapshot stored decided)) =
        some members := by
    rw [kept, copied] at candidate
    exact candidate
  have small : ∀ id bond, L2Staking.bondAt stored id = some bond → bond.key.ckPrefix < 2^8 := by
    intro id bond found
    obtain ⟨⟨caller, pop, accepted⟩, -⟩ := L2Staking.reachable_keys_registered reached found
    exact (canonical caller bond.key pop accepted).1
  obtain ⟨seat, id, bond, inSeat, found, keyIs, powerIs⟩ := candidate_member small atStore listed
  obtain ⟨⟨caller, pop, accepted⟩, -⟩ := L2Staking.reachable_keys_registered reached found
  have addressIs := (canonical caller bond.key pop accepted).2
  obtain ⟨unwithdrawn, open', -⟩ := L2Staking.reachable_seated_eligible reached
    (((L2Staking.reachable_seat_bijection reached).1 seat id).mp inSeat) found
  obtain ⟨-, -, current, currentAt, currentKey, lower, late⟩ :=
    run_tracks (key := bond.key) since stored between reached (configIs.trans startedConfig)
      ⟨bond, found, rfl, by rw [open']; unfold L2Staking.noExit; omega,
        fun withdrawn ↦ by rw [unwithdrawn] at withdrawn; cases withdrawn⟩
  rw [← ran] at currentAt
  refine ⟨Nat.pos_of_ne_zero positive, id, seat, bond, ?_, inSeat, found, powerIs,
    fun calls report inRange early notEntered ↦ ?_⟩
  · rw [keyIs, ← addressIs, ← currentKey]
    exact (L2Staking.reachable_keys_registered startedReachable currentAt).2
  obtain ⟨finalReachable, finalConfig, held, heldAt, heldKey, after, withdrawnLate⟩ :=
    run_tracks (key := bond.key) (decided := started.state.snapshot.lastFullStoreHeight)
      (bound := report.height) calls started.state
      (fun call listed ↦ ⟨Nat.le_trans upper (inRange call listed).1, (inRange call listed).2⟩)
      startedReachable startedConfig ⟨current, currentAt, currentKey, lower,
        fun withdrawn ↦ by have := late withdrawn; omega⟩
  have notWithdrawn : held.withdrawn = false := by
    cases withdrawn : held.withdrawn
    · rfl
    · have := withdrawnLate withdrawn
      omega
  have finalIndex := (L2Staking.reachable_keys_registered finalReachable heldAt).2
  refine ⟨held, heldAt, notWithdrawn, by omega, ?_, fun staked gen a b sigA sigB evidence ↦
    slash_succeeds paysOut notEntered (by rw [finalConfig]; omega) heldAt notWithdrawn staked
      evidence⟩
  rw [keyIs, ← addressIs, ← heldKey]
  exact finalIndex

/-- A guest double sign is evidence `slashDoubleSign` accepts (STAKE-4.1-31, STAKE-4.1-32). Two
votes of one key that verify under the generation's chain id, of one type, height and round,
for different blocks, pass `doubleSign` against the bond registered to the key's address. The
premises: the reporter submits each vote as `ReportsVotes` decodes it, no key has address 0, and
the votes' generation is not past the ledger's. -/
theorem double_sign_reported {verify : VerifyVote} {chainId : String} {generation : Nat}
    {address : Hash → Nat} {report : Vote → Report} {staking : L2Staking.State}
    {adapters : L2Staking.Adapters} {key : Hash} {a b : Vote} {id : Nat}
    (reports : ReportsVotes verify chainId generation address adapters.recoverVote report)
    (doubled : DoubleSign verify chainId key a b) (addressed : address key ≠ 0)
    (registered : bondForKey staking (address key) = some id)
    (fits : generation < limit48) (current : generation ≤ staking.generation) :
    L2Staking.doubleSign staking adapters generation (report a).vote (report b).vote
      (report a).signature (report b).signature = some id := by
  obtain ⟨aKey, bKey, kind, sameKind, sameHeight, sameRound, differ, aOk, bOk⟩ := doubled
  obtain ⟨aKind, aHeight, aRound, aRecovers⟩ := reports.1 a aOk
  obtain ⟨bKind, bHeight, bRound, bRecovers⟩ := reports.1 b bOk
  have distinct : (report a).vote.blockId ≠ (report b).vote.blockId :=
    fun same ↦ differ (reports.2 a b aOk bOk same)
  unfold L2Staking.doubleSign
  rw [aRecovers, bRecovers, aKey, bKey]
  rw [ite_eq_left ⟨by omega, by omega, by omega, by omega, fits, current, distinct⟩]
  exact (ite_eq_left ⟨addressed, rfl⟩).trans registered

/-- `slashDoubleSign` reverts when the first vote's recovered signer has no registered bond. -/
theorem unbonded_double_sign_reverts {staking : L2Staking.State} {adapters : L2Staking.Adapters}
    {ctx : L2Staking.Context} {generation : Nat} {a b : L2Staking.Vote} {sigA sigB : Hash}
    (unbonded : ∀ signer, adapters.recoverVote generation a sigA = some signer →
      bondForKey staking signer = none) :
    L2Staking.execute staking adapters ctx (.slashDoubleSign generation a b sigA sigB) = none := by
  have rejected : L2Staking.doubleSign staking adapters generation a b sigA sigB = none := by
    unfold L2Staking.doubleSign
    cases recovered : adapters.recoverVote generation a sigA with
    | none => simp
    | some signer =>
      cases adapters.recoverVote generation b sigB with
      | none => simp
      | some _ => simp [unbonded signer recovered]
  simp [L2Staking.execute, L2Staking.transact, rejected]

/-! ### The fallback key set -/

private def witnessAddress (key : Hash) : Nat := key % 2^160

private def witnessAdapters : L2Staking.Adapters :=
  { registerOK := fun _ key _ ↦ decide (key.ckPrefix < 2^8 ∧
      key.ckAddr = witnessAddress (compressedKey key.ckPrefix key.ckX))
    recoverVote := fun _ _ signature ↦ some signature
    transfersOK := fun _ ↦ true }

/-- One seat, deployment units, `withdrawalDelay` 7 = 3 + 2 + 2. -/
private def witnessConfig : L2Staking.Config :=
  ⟨1, 867361738, 867361738, 1, 1, 10000, 7, 0, 99, 9, 2500, 0⟩

/-- One bond, key prefix 3 and x 8, registers at height 1; the block start at 2 seats it in the
snapshot. -/
private def witnessStaking : L2Staking.State :=
  runCalls witnessAdapters (L2Staking.State.empty witnessConfig)
    [(1, .transaction 101 77 (.register ⟨8, 3, 8⟩ 867361738 0)), (2, .blockStart 0 0 true)]

private def witnessRules : Rules := ⟨fun _ ↦ true, fun _ ↦ 7⟩

private def witnessMembers : List Member := [⟨compressedKey 2 5, 1⟩, ⟨compressedKey 2 6, 1⟩]

private def witnessVote (key blockHash : Hash) : Vote := ⟨key, 2, 4, 0, some ⟨blockHash, 1, 0⟩, 0, []⟩

private def witnessCommit (blockHash : Hash) : Commit :=
  ⟨4, 0, ⟨blockHash, 1, 0⟩,
    [witnessVote (compressedKey 2 5) blockHash, witnessVote (compressedKey 2 6) blockHash]⟩

/-- The fallback key set is not slashable (COMM-4.3-8c, LIMIT-12-23). A witness: a ledger
reached from its empty state holds one bond in a live seat, recorded by the block start at
height 2. Its stake is below the anchor's threshold, so decision at 2 opens the fallback keys,
which sign height 4. That set signs two commits for different blocks at height 4, round 0, and
both pass `validCommit`. Every fallback key signed both, none has a registered bond, and
`slashDoubleSign` reverts against every bond for evidence recovered to a fallback key's
address. -/
theorem fallback_double_sign_unslashable :
    ∃ (rules : Rules) (verify : VerifyVote) (chainId : String) (adapters : L2Staking.Adapters)
      (address : Hash → Nat) (staking : L2Staking.State) (anchor : Anchor)
      (fallbackKeys : List Hash) (members : List Member) (first second : Commit),
      L2Staking.Reachable adapters staking ∧ CanonicalRegistration adapters address ∧
      staking.snapshot.height = 2 ∧ L2Staking.bondInSeat staking 0 = some 0 ∧
      usableCandidate rules 2 anchor.minTotalStake
        (L2StakingProtocol.snapshotWords staking.snapshot) = none ∧
      decision rules 2 (L2StakingProtocol.snapshotWords staking.snapshot) anchor fallbackKeys =
        some members ∧
      validCommit rules verify chainId 4 first.blockId.hash members first = true ∧
      validCommit rules verify chainId 4 second.blockId.hash members second = true ∧
      first.round = second.round ∧ first.blockId ≠ second.blockId ∧
      commonSigners verify chainId members first second = members ∧
      ∀ member ∈ members, bondForKey staking (address member.key) = none ∧
        ∀ generation a b sigA sigB ctx,
          adapters.recoverVote generation a sigA = some (address member.key) →
          L2Staking.execute staking adapters ctx (.slashDoubleSign generation a b sigA sigB) =
            none := by
  refine ⟨witnessRules, fun _ _ ↦ true, "etna", witnessAdapters, witnessAddress, witnessStaking,
    ⟨10^18, 7⟩, [compressedKey 2 5, compressedKey 2 6], witnessMembers, witnessCommit 100,
    witnessCommit 101, ⟨_, _, rfl⟩, ?_, by decide +kernel, by decide +kernel, by decide +kernel,
    by decide +kernel, by decide +kernel, by decide +kernel, rfl, by decide +kernel,
    by decide +kernel, fun member listed ↦ ?_⟩
  · intro caller key pop accepted
    simpa [witnessAdapters] using accepted
  · have choices : member = ⟨compressedKey 2 5, 1⟩ ∨ member = ⟨compressedKey 2 6, 1⟩ := by
      simpa [witnessMembers] using listed
    rcases choices with rfl | rfl <;>
      refine ⟨by decide +kernel, fun generation a b sigA sigB ctx recovered ↦
        unbonded_double_sign_reverts fun signer other ↦ ?_⟩ <;>
      rw [recovered] at other <;> cases other <;> decide +kernel

end Etna.Design.Accountability
