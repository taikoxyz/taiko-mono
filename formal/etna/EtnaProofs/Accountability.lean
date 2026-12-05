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

open L2Staking (Bond Key noExit bondForKey writeBond writeSeat releaseSeat seatEligibleBond)

private theorem index_lt {α : Type} {xs : Array α} {i : Nat} {a : α} (found : xs[i]? = some a) :
    i < xs.size := by
  by_cases inside : i < xs.size
  · exact inside
  · rw [Array.getElem?_eq_none (Nat.le_of_not_lt inside)] at found
    cases found

/-- A live seat's bond exists, holds that seat, has not exited and is unwithdrawn. -/
private def SeatsSound (s : L2Staking.State) : Prop :=
  ∀ seat occupant, L2Staking.liveSeat s seat = some occupant →
    ∃ bond, s.bonds[occupant.bondId]? = some bond ∧ bond.seat = some seat ∧
      bond.exitHeight = noExit ∧ bond.withdrawn = false

/-- Each registered key is canonical, its ckAddr is the address of that key, and `bondForKey`
finds the key's own bond. -/
private def KeysSound (address : Hash → Nat) (keys : Array Key) : Prop :=
  ∀ (i : Nat) key, keys[i]? = some key → key.ckPrefix < 2^8 ∧
    key.ckAddr = address (compressedKey key.ckPrefix key.ckX) ∧
    keys.findIdx? (·.ckAddr == key.ckAddr) = some i

private def Sound (address : Hash → Nat) (s : L2Staking.State) : Prop :=
  SeatsSound s ∧ KeysSound address (s.bonds.map Bond.key)

/-- One call's effect on a bond: its key stays, and either its exit and withdrawal stay, or an
unwithdrawn bond stays unwithdrawn with an exit no lower than the old one or the call's height,
or `withdraw` sets it withdrawn at least `delay` blocks after its exit. -/
private def Step (delay height : Nat) (old new : Bond) : Prop :=
  new.key = old.key ∧
    ((new.exitHeight = old.exitHeight ∧ new.withdrawn = old.withdrawn) ∨
      (old.withdrawn = false ∧ new.withdrawn = false ∧ min old.exitHeight height ≤ new.exitHeight) ∨
      (old.withdrawn = false ∧ new.withdrawn = true ∧ new.exitHeight = old.exitHeight ∧
        old.exitHeight + delay ≤ height))

private def Keeps (old new : Bond) : Prop :=
  new.key = old.key ∧ new.exitHeight = old.exitHeight ∧ new.withdrawn = old.withdrawn

/-- Every bond of `before` is still present in `after`, related by `relate`. -/
private def Within (relate : Bond → Bond → Prop) (before after : Array Bond) : Prop :=
  ∀ (i : Nat) old, before[i]? = some old → ∃ new, after[i]? = some new ∧ relate old new

private theorem within_refl {relate : Bond → Bond → Prop} (refl : ∀ bond, relate bond bond)
    (bonds : Array Bond) : Within relate bonds bonds :=
  fun _ old found ↦ ⟨old, found, refl old⟩

private theorem within_set {relate : Bond → Bond → Prop} (refl : ∀ bond, relate bond bond)
    {bonds : Array Bond} {id : Nat} {placed : Bond}
    (moved : ∀ old, bonds[id]? = some old → relate old placed) :
    Within relate bonds (bonds.setIfInBounds id placed) := by
  intro i old found
  rw [Array.getElem?_setIfInBounds]
  by_cases same : id = i
  · subst same
    exact ⟨placed, by simp [index_lt found], moved old found⟩
  · exact ⟨old, by simp [same, found], refl old⟩

private theorem within_trans {relate : Bond → Bond → Prop}
    (trans : ∀ a b c, relate a b → relate b c → relate a c) {xs ys zs : Array Bond}
    (first : Within relate xs ys) (second : Within relate ys zs) : Within relate xs zs := by
  intro i old found
  obtain ⟨middle, middleAt, related⟩ := first i old found
  obtain ⟨new, newAt, next⟩ := second i middle middleAt
  exact ⟨new, newAt, trans _ _ _ related next⟩

private theorem keeps_refl (bond : Bond) : Keeps bond bond := ⟨rfl, rfl, rfl⟩

private theorem keeps_trans (a b c : Bond) (first : Keeps a b) (second : Keeps b c) :
    Keeps a c :=
  ⟨second.1.trans first.1, second.2.1.trans first.2.1, second.2.2.trans first.2.2⟩

private theorem step_refl (delay height : Nat) (bond : Bond) : Step delay height bond bond :=
  ⟨rfl, Or.inl ⟨rfl, rfl⟩⟩

private theorem step_of_keeps {delay height : Nat} {old new : Bond} (kept : Keeps old new) :
    Step delay height old new :=
  ⟨kept.1, Or.inl kept.2⟩

private theorem keys_set {bonds : Array Bond} {id : Nat} {placed : Bond}
    (sameKey : ∀ old, bonds[id]? = some old → placed.key = old.key) :
    (bonds.setIfInBounds id placed).map Bond.key = bonds.map Bond.key := by
  apply Array.ext_getElem?
  intro i
  simp only [Array.getElem?_map, Array.getElem?_setIfInBounds]
  by_cases same : id = i
  · subst same
    by_cases inside : id < bonds.size
    · rw [ite_eq_left rfl, ite_eq_left inside, Array.getElem?_eq_getElem inside]
      simp [sameKey _ (Array.getElem?_eq_getElem inside)]
    · simp [inside]
  · simp [same]

/-- Bonds related by `Keeps`, with the same count, have the same keys. -/
private theorem keys_of_within {before after : Array Bond} (size : after.size = before.size)
    (kept : Within Keeps before after) : after.map Bond.key = before.map Bond.key := by
  apply Array.ext_getElem?
  intro i
  simp only [Array.getElem?_map]
  by_cases inside : i < before.size
  · obtain ⟨new, newAt, related⟩ := kept i _ (Array.getElem?_eq_getElem inside)
    rw [newAt, Array.getElem?_eq_getElem inside]
    simp [related.1]
  · rw [Array.getElem?_eq_none (Nat.le_of_not_lt inside),
      Array.getElem?_eq_none (by omega)]

private theorem bondForKey_keys (s : L2Staking.State) (address : Nat) :
    bondForKey s address = (s.bonds.map Bond.key).findIdx? (·.ckAddr == address) := by
  rw [Array.findIdx?_map]
  rfl

private theorem keysSound_push {address : Hash → Nat} {keys : Array Key} {key : Key}
    (sound : KeysSound address keys)
    (canonical : key.ckPrefix < 2^8 ∧ key.ckAddr = address (compressedKey key.ckPrefix key.ckX))
    (fresh : keys.findIdx? (·.ckAddr == key.ckAddr) = none) :
    KeysSound address (keys.push key) := by
  intro i found listed
  rw [Array.getElem?_push] at listed
  split at listed
  next atEnd =>
    cases listed
    refine ⟨canonical.1, canonical.2, ?_⟩
    rw [Array.findIdx?_push, fresh, atEnd]
    simp
  next =>
    obtain ⟨prefixOk, addressOk, own⟩ := sound i found listed
    refine ⟨prefixOk, addressOk, ?_⟩
    rw [Array.findIdx?_push, own]
    rfl

private theorem liveSeat_writeSeat (s : L2Staking.State) (k seat : Nat)
    (occupant : Option L2Staking.LiveSeat) :
    L2Staking.liveSeat (writeSeat s k occupant) seat =
      if k = seat then (if k < s.seats.size then occupant else none)
      else L2Staking.liveSeat s seat := by
  unfold L2Staking.liveSeat writeSeat
  rw [Array.getElem?_setIfInBounds]
  by_cases same : k = seat
  · subst same
    by_cases inside : k < s.seats.size <;> simp [inside]
  · simp [same]

private theorem releaseSeat_bonds (s : L2Staking.State) (id : Nat) (bond : Bond) :
    (releaseSeat s id bond).bonds = s.bonds.setIfInBounds id { bond with seat := none } := by
  unfold releaseSeat
  split <;> rfl

private theorem releaseSeat_config (s : L2Staking.State) (id : Nat) (bond : Bond) :
    (releaseSeat s id bond).config = s.config := by
  unfold releaseSeat
  split <;> rfl

private theorem seatsSound_writeBond {s : L2Staking.State} {id : Nat} {bond : Bond}
    (sound : SeatsSound s)
    (holds : ∀ seat occupant, L2Staking.liveSeat s seat = some occupant →
      occupant.bondId = id →
        bond.seat = some seat ∧ bond.exitHeight = noExit ∧ bond.withdrawn = false) :
    SeatsSound (writeBond s id bond) := by
  intro seat occupant live
  obtain ⟨old, oldAt, rest⟩ := sound seat occupant live
  simp only [writeBond, Array.getElem?_setIfInBounds]
  by_cases same : id = occupant.bondId
  · subst same
    exact ⟨bond, by simp [index_lt oldAt], holds seat occupant live rfl⟩
  · exact ⟨old, by simp [same, oldAt], rest⟩

private theorem seatsSound_releaseSeat {s : L2Staking.State} {id : Nat} {bond : Bond}
    (sound : SeatsSound s)
    (holds : ∀ seat occupant, L2Staking.liveSeat s seat = some occupant →
      occupant.bondId = id → bond.seat = some seat) :
    SeatsSound (releaseSeat s id bond) := by
  intro seat occupant live
  have before : L2Staking.liveSeat s seat = some occupant ∧ bond.seat ≠ some seat := by
    cases held : bond.seat with
    | none =>
      simp only [releaseSeat, held] at live
      exact ⟨live, by simp⟩
    | some k =>
      simp only [releaseSeat, held, liveSeat_writeSeat] at live
      by_cases same : k = seat
      · simp [same] at live
      · rw [ite_eq_right same] at live
        exact ⟨live, by simp [same]⟩
  obtain ⟨old, oldAt, rest⟩ := sound seat occupant before.1
  have other : id ≠ occupant.bondId :=
    fun same ↦ before.2 (holds seat occupant before.1 same.symm)
  refine ⟨old, ?_, rest⟩
  rw [releaseSeat_bonds, Array.getElem?_setIfInBounds, ite_eq_right other]
  exact oldAt

private theorem seatEligibleBond_sound {s t : L2Staking.State} {id : Nat} {bond : Bond}
    (sound : SeatsSound s)
    (holds : ∀ seat occupant, L2Staking.liveSeat s seat = some occupant →
      occupant.bondId = id →
        bond.seat = some seat ∧ bond.exitHeight = noExit ∧ bond.withdrawn = false)
    (inside : id < s.bonds.size) (seated : seatEligibleBond s id bond = some t) :
    SeatsSound t ∧ t.config = s.config ∧ ∃ placed : Bond,
      t.bonds = s.bonds.setIfInBounds id placed ∧ Keeps bond placed := by
  unfold seatEligibleBond at seated
  split at seated
  next eligible =>
    obtain ⟨k, vacant, seated⟩ := Option.bind_eq_some_iff.mp seated
    cases Option.some.inj seated
    simp only [L2Staking.eligible, Bool.and_eq_true, decide_eq_true_eq,
      Option.isNone_iff_eq_none] at eligible
    obtain ⟨⟨unwithdrawn, open', -⟩, unseated⟩ := eligible
    have kInside := (Array.findIdx?_eq_some_iff_getElem.mp vacant).1
    refine ⟨?_, rfl, { bond with seat := some k }, rfl, rfl, rfl, rfl⟩
    intro seat occupant live
    rw [liveSeat_writeSeat] at live
    by_cases same : k = seat
    · subst same
      simp only [↓reduceIte, writeBond, kInside] at live
      cases live
      exact ⟨{ bond with seat := some k }, by simp [writeSeat, writeBond, inside], rfl, open',
        unwithdrawn⟩
    · rw [ite_eq_right same] at live
      obtain ⟨old, oldAt, rest⟩ := sound seat occupant live
      have other : id ≠ occupant.bondId := fun equal ↦ by
        have held := (holds seat occupant live equal.symm).1
        rw [unseated] at held
        cases held
      exact ⟨old, by simp [writeSeat, writeBond, other, oldAt], rest⟩
  next =>
    cases Option.some.inj seated
    exact ⟨seatsSound_writeBond sound holds, rfl, bond, rfl, keeps_refl bond⟩

/-- A write of a `Step` of one bond keeps the ledger's keys and moves its bonds by `Step`. -/
private theorem set_moves {address : Hash → Nat} {bonds : Array Bond} {id : Nat}
    {bond placed : Bond} {delay height : Nat} (keys : KeysSound address (bonds.map Bond.key))
    (found : bonds[id]? = some bond) (moved : Step delay height bond placed) :
    KeysSound address ((bonds.setIfInBounds id placed).map Bond.key) ∧
      Within (Step delay height) bonds (bonds.setIfInBounds id placed) := by
  have only : ∀ old, bonds[id]? = some old → old = bond :=
    fun old other ↦ Option.some.inj (other.symm.trans found)
  refine ⟨?_, within_set (step_refl _ _) fun old other ↦ (only old other) ▸ moved⟩
  rw [keys_set fun old other ↦ (only old other) ▸ moved.1]
  exact keys

/-- A seat that holds bond `id` is the seat `bond` records, when `bond` is the stored bond. -/
private theorem held_seat {s : L2Staking.State} {id : Nat} {bond : Bond} (sound : SeatsSound s)
    (found : s.bonds[id]? = some bond) {seat : Nat} {occupant : L2Staking.LiveSeat}
    (live : L2Staking.liveSeat s seat = some occupant) (same : occupant.bondId = id) :
    bond.seat = some seat ∧ bond.exitHeight = noExit ∧ bond.withdrawn = false := by
  obtain ⟨old, oldAt, rest⟩ := sound seat occupant live
  rw [same, found] at oldAt
  cases oldAt
  exact rest

/-- One successful transaction keeps the ledger sound and its configuration, and moves each
existing bond by one `Step` at the transaction's height. -/
private theorem transact_sound {adapters : L2Staking.Adapters} {address : Hash → Nat}
    (canonical : CanonicalRegistration adapters address) {s : L2Staking.State}
    {ctx : L2Staking.Context} {action : L2Staking.Action} {result : L2Staking.Result}
    (sound : Sound address s) (done : L2Staking.transact s adapters ctx action = some result) :
    Sound address result.state ∧ result.state.config = s.config ∧
      Within (Step s.config.withdrawalDelay ctx.height) s.bonds result.state.bonds := by
  obtain ⟨seats, keys⟩ := sound
  cases action with
  | register key amount pop =>
    unfold L2Staking.transact at done
    dsimp only at done
    split at done
    · cases done
    next rejected =>
      obtain ⟨updated, seated, done⟩ := Option.bind_eq_some_iff.mp done
      cases Option.some.inj done
      have fresh : bondForKey s key.ckAddr = none := by
        cases found : bondForKey s key.ckAddr with
        | none => rfl
        | some _ => simp [found] at rejected
      have registered : adapters.registerOK ctx.caller key pop = true := by
        cases ok : adapters.registerOK ctx.caller key pop with
        | true => rfl
        | false => simp [ok] at rejected
      have pushedSound : SeatsSound
          { s with bonds := s.bonds.push { key, owner := ctx.caller, effStake := amount } } := by
        intro seat occupant live
        obtain ⟨old, oldAt, rest⟩ := seats seat occupant live
        refine ⟨old, ?_, rest⟩
        rw [Array.getElem?_push, ite_eq_right (Nat.ne_of_lt (index_lt oldAt))]
        exact oldAt
      obtain ⟨updatedSeats, updatedConfig, placed, updatedBonds, kept⟩ :=
        seatEligibleBond_sound pushedSound
          (fun seat occupant live same ↦ by
            obtain ⟨old, oldAt, -⟩ := seats seat occupant live
            have := index_lt oldAt
            omega)
          (by simp) seated
      refine ⟨⟨updatedSeats, ?_⟩, updatedConfig, ?_⟩
      · rw [updatedBonds, keys_set fun old found ↦ by
          rw [Array.getElem?_push_size] at found
          cases found
          exact kept.1, Array.map_push]
        exact keysSound_push keys (canonical _ _ _ registered)
          ((bondForKey_keys s key.ckAddr) ▸ fresh)
      · rw [updatedBonds]
        intro i old found
        refine ⟨old, ?_, step_refl _ _ old⟩
        rw [Array.getElem?_setIfInBounds, ite_eq_right (Nat.ne_of_gt (index_lt found)),
          Array.getElem?_push, ite_eq_right (Nat.ne_of_lt (index_lt found))]
        exact found
  | topUp id amount =>
    unfold L2Staking.transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      obtain ⟨updated, seated, done⟩ := Option.bind_eq_some_iff.mp done
      cases Option.some.inj done
      obtain ⟨-, unwithdrawn, open', -, -⟩ := allowed
      obtain ⟨updatedSeats, updatedConfig, placed, updatedBonds, kept⟩ :=
        seatEligibleBond_sound seats
          (fun seat occupant live same ↦ by
            obtain ⟨held, -, -⟩ := held_seat seats found live same
            exact ⟨held, open', unwithdrawn⟩)
          (index_lt found) seated
      obtain ⟨newKeys, within⟩ := set_moves keys found (step_of_keeps kept)
      refine ⟨⟨updatedSeats, ?_⟩, updatedConfig, ?_⟩
      · rw [updatedBonds]; exact newKeys
      · rw [updatedBonds]; exact within
    · cases done
  | requestExit id =>
    unfold L2Staking.transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨-, unwithdrawn, -, -⟩ := allowed
      obtain ⟨newKeys, within⟩ := set_moves (delay := s.config.withdrawalDelay)
        (height := ctx.height) keys found
        (placed := { { bond with exitHeight := ctx.height } with seat := none })
        ⟨rfl, Or.inr (Or.inl ⟨unwithdrawn, unwithdrawn, Nat.min_le_right _ _⟩)⟩
      refine ⟨⟨seatsSound_releaseSeat seats fun seat occupant live same ↦
        (held_seat seats found live same).1, ?_⟩, releaseSeat_config _ _ _, ?_⟩
      · rw [releaseSeat_bonds]; exact newKeys
      · rw [releaseSeat_bonds]; exact within
    · cases done
  | withdraw id recipient =>
    unfold L2Staking.transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨unwithdrawn, exited, late, -⟩ := allowed
      obtain ⟨newKeys, within⟩ := set_moves (delay := s.config.withdrawalDelay)
        (height := ctx.height) keys found
        (placed := { bond with owner := 0, effStake := 0, withdrawn := true })
        ⟨rfl, Or.inr (Or.inr ⟨unwithdrawn, rfl, rfl, late⟩)⟩
      exact ⟨⟨seatsSound_writeBond seats fun seat occupant live same ↦
        absurd (held_seat seats found live same).2.1 exited, newKeys⟩, rfl, within⟩
    · cases done
  | slashDoubleSign id a b sigA sigB =>
    unfold L2Staking.transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨unwithdrawn, -, -⟩ := allowed
      obtain ⟨newKeys, within⟩ := set_moves (delay := s.config.withdrawalDelay)
        (height := ctx.height) keys found
        (placed := { { bond with effStake := 0, exitHeight := min bond.exitHeight ctx.height } with
          seat := none })
        ⟨rfl, Or.inr (Or.inl ⟨unwithdrawn, unwithdrawn, Nat.le_refl _⟩)⟩
      refine ⟨⟨seatsSound_releaseSeat seats fun seat occupant live same ↦
        (held_seat seats found live same).1, ?_⟩, releaseSeat_config _ _ _, ?_⟩
      · rw [releaseSeat_bonds]; exact newKeys
      · rw [releaseSeat_bonds]; exact within
    · cases done
  | forfeit id incidentId validUntil =>
    unfold L2Staking.transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨-, unwithdrawn, -, -, -⟩ := allowed
      obtain ⟨newKeys, within⟩ := set_moves (delay := s.config.withdrawalDelay)
        (height := ctx.height) keys found
        (placed := { { bond with
          effStake := bond.effStake - L2Staking.roundedPenalty bond.effStake s.config.forfeitBps
          exitHeight := min bond.exitHeight ctx.height
          forfeited := true } with seat := none })
        ⟨rfl, Or.inr (Or.inl ⟨unwithdrawn, unwithdrawn, Nat.le_refl _⟩)⟩
      refine ⟨⟨seatsSound_releaseSeat seats fun seat occupant live same ↦
        (held_seat seats found live same).1, ?_⟩, releaseSeat_config _ _ _, ?_⟩
      · rw [releaseSeat_bonds]; exact newKeys
      · rw [releaseSeat_bonds]; exact within
    · cases done

private theorem execute_sound {adapters : L2Staking.Adapters} {address : Hash → Nat}
    (canonical : CanonicalRegistration adapters address) {s : L2Staking.State}
    {ctx : L2Staking.Context} {action : L2Staking.Action} {result : L2Staking.Result}
    (sound : Sound address s) (done : L2Staking.execute s adapters ctx action = some result) :
    Sound address result.state ∧ result.state.config = s.config ∧
      Within (Step s.config.withdrawalDelay ctx.height) s.bonds result.state.bonds := by
  unfold L2Staking.execute at done
  split at done
  · cases done
  · obtain ⟨inner, transacted, done⟩ := Option.bind_eq_some_iff.mp done
    split at done
    · cases Option.some.inj done
      obtain ⟨innerSound, -, within⟩ := transact_sound canonical sound transacted
      exact ⟨innerSound, rfl, within⟩
    · cases done

/-- `t` keeps `s`'s seats sound, its configuration, its bond count and each bond's key, exit and
withdrawal. -/
private def Kept (s t : L2Staking.State) : Prop :=
  SeatsSound t ∧ t.config = s.config ∧ t.bonds.size = s.bonds.size ∧ Within Keeps s.bonds t.bonds

private theorem kept_refl {s : L2Staking.State} (sound : SeatsSound s) : Kept s s :=
  ⟨sound, rfl, rfl, within_refl keeps_refl _⟩

private theorem kept_trans {s t u : L2Staking.State} (first : Kept s t) (second : Kept t u) :
    Kept s u :=
  ⟨second.1, second.2.1.trans first.2.1, second.2.2.1.trans first.2.2.1,
    within_trans keeps_trans first.2.2.2 second.2.2.2⟩

private theorem kept_writeBond {s : L2Staking.State} {id : Nat} {old bond : Bond}
    (sound : SeatsSound s) (found : s.bonds[id]? = some old) (kept : Keeps old bond)
    (sameSeat : bond.seat = old.seat) : Kept s (writeBond s id bond) := by
  refine ⟨seatsSound_writeBond sound fun seat occupant live same ↦ ?_, rfl, by simp [writeBond],
    within_set keeps_refl fun other at' ↦ ?_⟩
  · obtain ⟨held, open', unwithdrawn⟩ := held_seat sound found live same
    exact ⟨sameSeat.trans held, kept.2.1.trans open', kept.2.2.trans unwithdrawn⟩
  · rw [found] at at'
    cases at'
    exact kept

private theorem kept_releaseSeat {s : L2Staking.State} {id : Nat} {old bond : Bond}
    (sound : SeatsSound s) (found : s.bonds[id]? = some old) (kept : Keeps old bond)
    (sameSeat : bond.seat = old.seat) : Kept s (releaseSeat s id bond) := by
  refine ⟨seatsSound_releaseSeat sound fun seat occupant live same ↦
      sameSeat.trans (held_seat sound found live same).1, releaseSeat_config _ _ _, ?_, ?_⟩
  · rw [releaseSeat_bonds]; simp
  · rw [releaseSeat_bonds]
    exact within_set keeps_refl fun other at' ↦ by
      rw [found] at at'
      cases at'
      exact kept

private theorem countMiss_kept (bitmap : Nat) (s : L2Staking.State) (seat : Nat)
    (sound : SeatsSound s) : Kept s (L2Staking.countMiss bitmap s seat) := by
  unfold L2Staking.countMiss
  split
  · exact kept_refl sound
  next occupant live =>
    refine ⟨?_, rfl, rfl, within_refl keeps_refl _⟩
    intro other replaced found
    rw [liveSeat_writeSeat] at found
    by_cases same : seat = other
    · subst same
      rw [ite_eq_left rfl] at found
      split at found
      · cases found
        exact sound seat occupant live
      · cases found
    · rw [ite_eq_right same] at found
      exact sound other replaced found

private theorem penalize_kept (prior : L2Staking.State × List L2Staking.Transfer) (seat : Nat)
    (sound : SeatsSound prior.1) : Kept prior.1 (L2Staking.penalize prior seat).1 := by
  obtain ⟨s, transfers⟩ := prior
  unfold L2Staking.penalize
  dsimp only at sound ⊢
  split
  · exact kept_refl sound
  next occupant live =>
    split
    · exact kept_refl sound
    · split
      · exact kept_refl sound
      next bond found =>
        have found : s.bonds[occupant.bondId]? = some bond := found
        dsimp only
        split
        · exact kept_writeBond sound found ⟨rfl, rfl, rfl⟩ rfl
        · exact kept_releaseSeat sound found ⟨rfl, rfl, rfl⟩ rfl

private theorem releaseMissedSeat_kept (s : L2Staking.State) (seat : Nat) (sound : SeatsSound s) :
    Kept s (L2Staking.releaseMissedSeat s seat) := by
  unfold L2Staking.releaseMissedSeat
  split
  · split
    · split
      next bond found =>
        exact kept_releaseSeat sound found ⟨rfl, rfl, rfl⟩ rfl
      · exact kept_refl sound
    · exact kept_refl sound
  · exact kept_refl sound

private theorem foldl_invariant {α β : Type} (f : β → α → β) (P : β → Prop)
    (step : ∀ b a, P b → P (f b a)) : ∀ (xs : List α) (b : β), P b → P (xs.foldl f b)
  | [], _, holds => holds
  | x :: xs, b, holds => foldl_invariant f P step xs (f b x) (step b x holds)

/-- A block start keeps the ledger sound, its configuration and every bond's key, exit and
withdrawal, and records the snapshot of the state it leaves at its height. -/
private theorem blockStart_sound {address : Hash → Nat} {s : L2Staking.State}
    {height caller generation bitmap : Nat} {ok : Bool} {result : L2Staking.Result}
    (sound : Sound address s)
    (started : L2Staking.blockStartTransition s height caller generation bitmap ok = some result) :
    Sound address result.state ∧ result.state.config = s.config ∧
      Within Keeps s.bonds result.state.bonds ∧
      result.state.snapshot = L2Staking.buildSnapshot result.state height ∧ height < limit48 := by
  unfold L2Staking.blockStartTransition at started
  split at started
  next checks =>
    simp only [Bool.and_eq_true, decide_eq_true_eq] at checks
    dsimp only at started
    cases Option.some.inj started
    have counted := foldl_invariant (L2Staking.countMiss bitmap) (Kept s)
      (fun b seat held ↦ kept_trans held (countMiss_kept bitmap b seat held.1))
      (List.range s.config.nMax) { s with generation } (kept_refl sound.1)
    have afterPenalty := foldl_invariant L2Staking.penalize (fun prior ↦ Kept s prior.1)
      (fun prior seat held ↦ kept_trans held (penalize_kept prior seat held.1))
      (List.range s.config.nMax) (_, []) counted
    obtain ⟨releasedSeats, releasedConfig, releasedSize, releasedKept⟩ :=
      foldl_invariant L2Staking.releaseMissedSeat (Kept s)
        (fun b seat held ↦ kept_trans held (releaseMissedSeat_kept b seat held.1))
        (List.range s.config.nMax) _ afterPenalty
    refine ⟨⟨releasedSeats, ?_⟩, releasedConfig, releasedKept, rfl, checks.2.2.1⟩
    dsimp only
    rw [keys_of_within releasedSize releasedKept]
    exact sound.2
  next => cases started

private theorem applyCall_sound {adapters : L2Staking.Adapters} {address : Hash → Nat}
    (canonical : CanonicalRegistration adapters address) {s : L2Staking.State}
    (sound : Sound address s) (call : Nat × StakingCall) :
    Sound address (applyCall adapters s call) ∧ (applyCall adapters s call).config = s.config ∧
      Within (Step s.config.withdrawalDelay call.1) s.bonds (applyCall adapters s call).bonds := by
  obtain ⟨height, call⟩ := call
  cases call with
  | blockStart generation bitmap ok =>
    simp only [applyCall, L2Staking.onBlockStart]
    cases started : L2Staking.blockStartTransition s height L2Staking.systemCaller generation
      bitmap ok with
    | none => exact ⟨sound, rfl, within_refl (step_refl _ _) _⟩
    | some result =>
      obtain ⟨resultSound, resultConfig, kept, -, -⟩ := blockStart_sound sound started
      exact ⟨resultSound, resultConfig, fun i old found ↦
        let ⟨new, newAt, related⟩ := kept i old found
        ⟨new, newAt, step_of_keeps related⟩⟩
  | transaction timestamp caller action =>
    simp only [applyCall]
    cases done : L2Staking.execute s adapters ⟨height, timestamp, caller, false⟩ action with
    | none => exact ⟨sound, rfl, within_refl (step_refl _ _) _⟩
    | some result => exact execute_sound canonical sound done

private theorem empty_sound (address : Hash → Nat) (config : L2Staking.Config) :
    Sound address (L2Staking.State.empty config) := by
  refine ⟨fun seat occupant live ↦ ?_, fun i key found ↦ ?_⟩
  · unfold L2Staking.liveSeat L2Staking.State.empty at live
    rw [Array.getElem?_replicate] at live
    split at live <;> cases live
  · simp [L2Staking.State.empty] at found

private theorem reachable_sound {adapters : L2Staking.Adapters} {address : Hash → Nat}
    (canonical : CanonicalRegistration adapters address) {s : L2Staking.State}
    (reachable : StakingReachable adapters s) : Sound address s := by
  obtain ⟨config, calls, rfl⟩ := reachable
  exact foldl_invariant (applyCall adapters) (Sound address)
    (fun b call held ↦ (applyCall_sound canonical held call).1) calls _ (empty_sound address config)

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
private theorem candidate_member {address : Hash → Nat} {rules : Rules} {s : L2Staking.State}
    {height recorded threshold : Nat} {members : List Member} {member : Member}
    (sound : Sound address s)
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
            have small := (sound.2 id bond.key (by simp [found])).1
            cases decode_packed small decodes
            exact ⟨seat, id, bond, idIs, found, rfl, rfl⟩
          · cases List.eq_of_mem_replicate inPadding
      · cases chosen
  · cases candidate

private theorem slash_succeeds {s : L2Staking.State} {adapters : L2Staking.Adapters}
    {ctx : L2Staking.Context} {id : Nat} {a b : L2Staking.Vote} {sigA sigB : Hash} {bond : Bond}
    (paysOut : PaysOut adapters) (notEntered : ctx.entered = false)
    (bounded : s.config.slashBountyBps < 10000) (found : s.bonds[id]? = some bond)
    (unwithdrawn : bond.withdrawn = false) (staked : 0 < bond.effStake)
    (evidence : L2Staking.doubleSign s adapters id a b sigA sigB = true) :
    ∃ result, L2Staking.execute s adapters ctx (.slashDoubleSign id a b sigA sigB) = some result ∧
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
      ite_eq_left (index_lt found)]
    rfl
  · generalize bond.effStake * s.config.slashBountyBps / 10000 = bounty at bountyLe ⊢
    split <;> simp only [paidOut, List.nil_append, List.cons_append] <;> omega

/-- Through calls at heights from `decided` to `bound`, bond `id` keeps its key and an exit at or
after `decided`, and it is withdrawn only `delay` blocks or more after that exit. -/
private theorem run_tracks {adapters : L2Staking.Adapters} {address : Hash → Nat}
    (canonical : CanonicalRegistration adapters address) {config : L2Staking.Config}
    {id decided bound : Nat} {key : Key} :
    ∀ (calls : List (Nat × StakingCall)) (s : L2Staking.State),
      (∀ call ∈ calls, decided ≤ call.1 ∧ call.1 ≤ bound) →
      Sound address s → s.config = config →
      (∃ held : Bond, s.bonds[id]? = some held ∧ held.key = key ∧ decided ≤ held.exitHeight ∧
        (held.withdrawn = true → held.exitHeight + config.withdrawalDelay ≤ bound)) →
      Sound address (runCalls adapters s calls) ∧ (runCalls adapters s calls).config = config ∧
        ∃ held : Bond, (runCalls adapters s calls).bonds[id]? = some held ∧ held.key = key ∧
          decided ≤ held.exitHeight ∧
          (held.withdrawn = true → held.exitHeight + config.withdrawalDelay ≤ bound)
  | [], _, _, sound, configIs, tracked => ⟨sound, configIs, tracked⟩
  | call :: rest, s, inRange, sound, configIs, ⟨held, heldAt, heldKey, after, withdrawnLate⟩ => by
    obtain ⟨nextSound, nextConfig, moved⟩ := applyCall_sound canonical sound call
    obtain ⟨lower, upper⟩ := inRange call List.mem_cons_self
    obtain ⟨new, newAt, newKey, change⟩ := moved id held heldAt
    refine run_tracks canonical rest (applyCall adapters s call)
      (fun other listed ↦ inRange other (List.mem_cons_of_mem _ listed)) nextSound
      (nextConfig.trans configIs) ⟨new, newAt, newKey.trans heldKey, ?_, fun withdrawn ↦ ?_⟩
    · rcases change with ⟨sameExit, -⟩ | ⟨-, -, later⟩ | ⟨-, -, sameExit, -⟩
      · omega
      · have := Nat.le_min.mpr ⟨after, lower⟩
        omega
      · omega
    · rcases change with ⟨sameExit, sameWithdrawn⟩ | ⟨-, stays, -⟩ | ⟨-, -, sameExit, late⟩
      · rw [sameExit]
        exact withdrawnLate (sameWithdrawn ▸ withdrawn)
      · rw [stays] at withdrawn
        cases withdrawn
      · rw [configIs] at late
        omega

/-- Candidate signers are slashable in time (section 1, "Slashing scope"; STAKE-4.1-28a). Let
the block start at `decided` record the snapshot, and let decision at `decided` choose that
snapshot's candidate set, which then signs `decided + 2`. Then:

* each member of that set is a bond in a live seat with voting power at least 1, so its stake
  is positive;
* take any calls at heights from `decided` up to a report below
  `decided + 2 + unsettled + evidenceWindow`. Through them the bond stays registered to the
  member's address and unwithdrawn. If it still holds principal, `slashDoubleSign` with any
  evidence that passes `doubleSign` takes all of it;
* under back-pressure, L1 has landed the block at `decided + 2` before L2 passes
  `decided + 2 + unsettled`.

Only `withdraw` releases a bond, and only `withdrawalDelay` blocks after its exit, which falls no
earlier than `decided`. The window rests on the deployment bound
`unsettled + 2 + evidenceWindow ≤ withdrawalDelay` of `Config.valid` and on nothing else. The
premises: registration accepts only canonical keys whose ckAddr is `address` of the key
(STAKE-4.1-4), token payments of held principal succeed, and the ledger is reachable from its
empty state. -/
theorem candidate_double_sign_slashable {adapters : L2Staking.Adapters} {address : Hash → Nat}
    {rules : Rules} {origin : GenerationOrigin} {originKeys : List Hash}
    {inputAt : Nat → Option DecisionInput} {unsettled evidenceWindow : Nat}
    {parent : L2Staking.State} {started : L2Staking.Result}
    {decided generation missBitmap : Nat} {anchor : Anchor} {fallbackKeys : List Hash}
    {members : List Member}
    (canonical : CanonicalRegistration adapters address) (paysOut : PaysOut adapters)
    (reachable : StakingReachable adapters parent)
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
    ∀ member ∈ members, 0 < member.power ∧
      ∃ id seat bond, bondForKey started.state (address member.key) = some id ∧
        L2Staking.bondInSeat started.state seat = some id ∧
        L2Staking.bondAt started.state id = some bond ∧
        member.power = bond.effStake / started.state.config.vpUnit ∧
        ∀ (calls : List (Nat × StakingCall)) (report : L2Staking.Context),
          (∀ call ∈ calls, decided ≤ call.1 ∧ call.1 ≤ report.height) →
          report.height < decided + 2 + unsettled + evidenceWindow → report.entered = false →
          ∃ held, L2Staking.bondAt (runCalls adapters started.state calls) id = some held ∧
            held.withdrawn = false ∧
            bondForKey (runCalls adapters started.state calls) (address member.key) = some id ∧
            (0 < held.effStake → ∀ a b sigA sigB,
              L2Staking.doubleSign (runCalls adapters started.state calls) adapters id a b sigA
                sigB = true →
              ∃ result, L2Staking.execute (runCalls adapters started.state calls) adapters report
                  (.slashDoubleSign id a b sigA sigB) = some result ∧
                (L2Staking.bondAt result.state id).map Bond.effStake = some 0 ∧
                paidOut result.transfers = held.effStake) := by
  have parentSound := reachable_sound canonical reachable
  obtain ⟨startedSound, startedConfig, -, recordedAt, decidedFits⟩ :=
    blockStart_sound parentSound blockStart
  have bounds := deployed
  simp only [L2Staking.Config.valid, decide_eq_true_eq] at bounds
  refine ⟨?_, ?_, fun member listed ↦ ?_⟩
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
  rw [recordedAt] at candidate
  obtain ⟨seat, id, bond, inSeat, found, keyIs, powerIs⟩ :=
    candidate_member startedSound candidate listed
  obtain ⟨-, addressIs, ownIndex⟩ := startedSound.2 id bond.key (by simp [found])
  obtain ⟨occupant, live, occupantIs⟩ := Option.map_eq_some_iff.mp inSeat
  obtain ⟨-, open', unwithdrawn⟩ := held_seat startedSound.1 found live occupantIs
  refine ⟨Nat.pos_of_ne_zero positive, id, seat, bond, ?_, inSeat, found, powerIs,
    fun calls report inRange early notEntered ↦ ?_⟩
  · rw [bondForKey_keys, keyIs, ← addressIs]
    exact ownIndex
  obtain ⟨finalSound, finalConfig, held, heldAt, heldKey, after, withdrawnLate⟩ :=
    run_tracks canonical (key := bond.key) calls started.state inRange startedSound
      startedConfig ⟨bond, found, rfl, by rw [open']; simp only [L2Staking.noExit]; omega,
        fun withdrawn ↦ by rw [unwithdrawn] at withdrawn; cases withdrawn⟩
  have notWithdrawn : held.withdrawn = false := by
    cases withdrawn : held.withdrawn
    · rfl
    · have := withdrawnLate withdrawn
      omega
  obtain ⟨-, -, finalIndex⟩ := finalSound.2 id held.key (by simp [heldAt])
  refine ⟨held, heldAt, notWithdrawn, ?_, fun staked a b sigA sigB evidence ↦
    slash_succeeds paysOut notEntered (by rw [finalConfig]; omega) heldAt notWithdrawn staked
      evidence⟩
  rw [bondForKey_keys, keyIs, ← addressIs, ← heldKey]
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
    (current : generation ≤ staking.generation) :
    L2Staking.doubleSign staking adapters id (report a).vote (report b).vote (report a).signature
      (report b).signature = true := by
  obtain ⟨aKey, bKey, kind, sameKind, sameHeight, sameRound, differ, aOk, bOk⟩ := doubled
  obtain ⟨aKind, aHeight, aRound, aGeneration, aRecovers⟩ := reports.1 a aOk
  obtain ⟨bKind, bHeight, bRound, bGeneration, bRecovers⟩ := reports.1 b bOk
  have distinct : (report a).vote.blockId ≠ (report b).vote.blockId :=
    fun same ↦ differ (reports.2 a b aOk bOk same)
  unfold L2Staking.doubleSign
  rw [aRecovers, bRecovers, aKey, bKey]
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  exact ⟨⟨by omega, by omega, by omega, by omega, by omega, by omega, distinct⟩, addressed,
    trivial, registered⟩

/-- `slashDoubleSign` reverts when the first vote's recovered signer has no registered bond. -/
theorem unbonded_double_sign_reverts {staking : L2Staking.State} {adapters : L2Staking.Adapters}
    {ctx : L2Staking.Context} {id : Nat} {a b : L2Staking.Vote} {sigA sigB : Hash}
    (unbonded : ∀ signer, adapters.recoverVote a sigA = some signer →
      bondForKey staking signer = none) :
    L2Staking.execute staking adapters ctx (.slashDoubleSign id a b sigA sigB) = none := by
  have rejected : L2Staking.doubleSign staking adapters id a b sigA sigB = false := by
    unfold L2Staking.doubleSign
    cases recovered : adapters.recoverVote a sigA with
    | none => simp
    | some signer =>
      cases adapters.recoverVote b sigB with
      | none => simp
      | some _ => simp [unbonded signer recovered]
  simp [L2Staking.execute, L2Staking.transact, rejected]

/-! ### The fallback key set -/

private def witnessAddress (key : Hash) : Nat := key % 2^160

private def witnessAdapters : L2Staking.Adapters :=
  { registerOK := fun _ key _ ↦ decide (key.ckPrefix < 2^8 ∧
      key.ckAddr = witnessAddress (compressedKey key.ckPrefix key.ckX))
    recoverVote := fun _ signature ↦ some signature
    transfersOK := fun _ ↦ true }

/-- One seat, deployment units, `withdrawalDelay` 7 = 3 + 2 + 2. -/
private def witnessConfig : L2Staking.Config :=
  ⟨1, 867361738, 867361738, 1, 1, 10000, 7, 0, 99, 9, 2500⟩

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
      StakingReachable adapters staking ∧ CanonicalRegistration adapters address ∧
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
        ∀ id a b sigA sigB ctx, adapters.recoverVote a sigA = some (address member.key) →
          L2Staking.execute staking adapters ctx (.slashDoubleSign id a b sigA sigB) = none := by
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
      refine ⟨by decide +kernel, fun id a b sigA sigB ctx recovered ↦
        unbonded_double_sign_reverts fun signer other ↦ ?_⟩ <;>
      rw [recovered] at other <;> cases other <;> decide +kernel

end Etna.Design.Accountability
