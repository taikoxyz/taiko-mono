import EtnaModel.LandingSegment
import EtnaProofs.PerBlockGuest
import EtnaProofs.PerBlockCommittee

namespace Etna.Design.LandingSegment
open PerBlockCommittee PerBlockGuest

private theorem sameSigningSet_refl (members : List Member) :
    sameSigningSet members members = true :=
  (sameSigningSet_iff _ _).mpr fun _ ↦ Iff.rfl

private theorem sameSigningSet_trans {first second third : List Member}
    (left : sameSigningSet first second = true) (right : sameSigningSet second third = true) :
    sameSigningSet first third = true := by
  rw [sameSigningSet_iff] at *
  exact fun member ↦ (left member).trans (right member)

private theorem acceptBlock_iff {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {set : Nat → Option (List Member)} {previous : Hash}
    {terminal : Bool} {blk : SegmentBlock} :
    acceptBlock rules verify chainId origin set previous terminal blk = true ↔
      rules.openCometHeader blk.cometHash = some blk.header ∧
      blk.header.lastBlockHash =
        (if blk.header.height = origin.height + 1 then none else some previous) ∧
      ∃ current next, set blk.header.height = some current ∧
        set (blk.header.height + 1) = some next ∧
        blk.header.validatorsHash = rules.hashValidatorSet current ∧
        blk.header.nextValidatorsHash = rules.hashValidatorSet next ∧
        checkRequiredCommit rules.committee verify chainId blk.header.height blk.cometHash
          terminal current next blk.commit = true := by
  unfold acceptBlock
  cases current : set blk.header.height <;> cases next : set (blk.header.height + 1) <;>
    simp [and_assoc]

private theorem checkRequiredCommit_relax {committee : Rules} {verify : VerifyVote}
    {chainId : String} {height : Nat} {hash : Hash} {current next : List Member}
    {commit : Option Commit} (terminal : Bool)
    (checked : checkRequiredCommit committee verify chainId height hash true current next commit =
      true) :
    checkRequiredCommit committee verify chainId height hash terminal current next commit =
      true := by
  unfold checkRequiredCommit at *
  simp only [commitRequired, Bool.true_or, ite_true] at checked
  split
  · exact checked
  · rfl

/-- Walking accepted blocks from a height above the origin, each block is covered by a later
verified commit over the same signing set. -/
private theorem acceptBlocks_covered {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)} :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash},
      origin.height < height →
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      ∀ blk ∈ blocks, coveredByCommit rules verify chainId set blocks blk
  | [], _, _, _, _, _, absent => nomatch absent
  | head :: rest, height, previous, later, accepted, blk, landed => by
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq] at accepted
    obtain ⟨⟨atHeight, headOk⟩, restOk⟩ := accepted
    have restCovered := acceptBlocks_covered (Nat.lt_succ_of_lt later) restOk
    rcases List.mem_cons.mp landed with same | inRest
    · subst same
      obtain ⟨opens, -, current, next, atCurrent, atNext, currentHash, nextHash, checked⟩ :=
        acceptBlock_iff.mp headOk
      refine ⟨⟨current, next, atCurrent, atNext, currentHash, nextHash⟩, ?_⟩
      by_cases required : rest.isEmpty = true ∨ sameSigningSet current next = false
      · obtain ⟨commit, has, valid⟩ := requiredCommit_qualifies required checked
        refine ⟨blk, List.mem_cons_self, current, commit, Nat.le_refl _, atCurrent, opens, has,
          valid, ?_, by simp [followLinks]⟩
        intro k lower upper
        rw [Nat.le_antisymm upper lower]
        exact ⟨current, atCurrent, sameSigningSet_refl current⟩
      · simp only [not_or, Bool.not_eq_true, Bool.not_eq_false] at required
        obtain ⟨nonempty, same⟩ := required
        match rest, restOk, restCovered, nonempty with
        | successor :: _, restOk, restCovered, _ =>
          simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq] at restOk
          obtain ⟨⟨successorAt, successorOk⟩, _⟩ := restOk
          have successorLink := (acceptBlock_iff.mp successorOk).2.1
          rw [ite_eq_right (by omega)] at successorLink
          obtain ⟨_, signed, signedIn, signers, commit, lower, atSigned, opensSigned, has, valid,
            constant, links⟩ := restCovered successor List.mem_cons_self
          refine ⟨signed, List.mem_cons_of_mem _ signedIn, signers, commit, by omega, atSigned,
            opensSigned, has, valid, ?_, ?_⟩
          · intro k lowerK upperK
            by_cases here : k = blk.header.height
            · obtain ⟨members, atSuccessor, successorSame⟩ :=
                constant (blk.header.height + 1) (by omega) (by omega)
              rw [atNext] at atSuccessor
              cases atSuccessor
              exact ⟨current, here ▸ atCurrent, sameSigningSet_trans same successorSame⟩
            · exact constant k (by omega) upperK
          · rw [show signed.header.height - blk.header.height =
                signed.header.height - successor.header.height + 1 by omega]
            simp [followLinks, links, successorLink, opens]
    · obtain ⟨sets, signed, signedIn, rest⟩ := restCovered blk inRest
      exact ⟨sets, signed, List.mem_cons_of_mem _ signedIn, rest⟩

private theorem boundarySets_origin_le {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {p : ProofCheckpoint} {openings : ValidatorOpenings}
    {sets : BoundarySets} (opened : boundarySets rules origin originKeys p openings = some sets) :
    origin.height ≤ p.height := by
  unfold boundarySets at opened
  split at opened
  · omega
  · split at opened
    · omega
    · contradiction

private theorem segmentSet_boundary {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {seg : Segment} {height : Nat} {members : List Member}
    (selected : segmentSet rules origin originKeys seg height = some members) :
    ∃ sets, boundarySets rules origin originKeys seg.checkpoint seg.openings = some sets := by
  unfold segmentSet at selected
  cases opened : boundarySets rules origin originKeys seg.checkpoint seg.openings with
  | none => simp [opened] at selected
  | some sets => exact ⟨sets, rfl⟩

/-- An accepted landing starts at or after the origin, has a first block, and opens the sets that
sign p, p + 1 and p + 2. -/
theorem accepted_segment_boundary {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash} {seg : Segment}
    (accepted : acceptSegment rules verify chainId origin originKeys seg = true) :
    origin.height ≤ seg.checkpoint.height ∧ ∃ first rest, seg.blocks = first :: rest ∧
      ∃ sets, boundarySets rules origin originKeys seg.checkpoint seg.openings = some sets := by
  unfold acceptSegment at accepted
  match blocks : seg.blocks, accepted with
  | [], accepted => simp at accepted
  | first :: rest, accepted =>
    simp only [List.isEmpty_cons, Bool.not_false, Bool.true_and, acceptBlocks, Bool.and_eq_true,
      beq_iff_eq] at accepted
    obtain ⟨⟨atHeight, firstOk⟩, _⟩ := accepted
    obtain ⟨-, -, current, -, atCurrent, -⟩ := acceptBlock_iff.mp firstOk
    obtain ⟨sets, opened⟩ := segmentSet_boundary atCurrent
    exact ⟨boundarySets_origin_le opened, first, rest, rfl, sets, opened⟩

/-- Segment soundness. In an accepted landing over (p,h], every block's validator hashes
commit the sets that sign it and its successor, and the block is an ancestor, through
last-block hashes, of a block b' at or above it whose commit carries more than two-thirds
of the own signing set of b', which signs every block from b to b'. -/
theorem accepted_landing_covered {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash} {seg : Segment}
    (accepted : acceptSegment rules verify chainId origin originKeys seg = true)
    {blk : SegmentBlock} (landed : blk ∈ seg.blocks) :
    coveredByCommit rules verify chainId (segmentSet rules origin originKeys seg) seg.blocks
      blk := by
  have afterOrigin := (accepted_segment_boundary accepted).1
  unfold acceptSegment at accepted
  simp only [Bool.and_eq_true] at accepted
  exact acceptBlocks_covered (by omega) accepted.2 blk landed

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

private theorem decision_valid {rules : Rules} {height : Nat} {snapshot : Snapshot}
    {anchor : Anchor} {keys : List Hash} {members : List Member}
    (selected : decision rules height snapshot anchor keys = some members) :
    validMembers rules members = true := by
  unfold decision at selected
  split at selected
  · split at selected
    next candidate =>
      cases Option.some.inj selected
      exact (usableCandidate_requirements candidate).2.2.2.2.2
    next => exact fallback_valid selected
  · contradiction

private theorem boundarySets_valid {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {p : ProofCheckpoint} {openings : ValidatorOpenings}
    {sets : BoundarySets} (opened : boundarySets rules origin originKeys p openings = some sets) :
    validMembers rules.committee sets.first = true ∧
      validMembers rules.committee sets.second = true := by
  by_cases atOrigin : p.height = origin.height
  · rw [boundary_origin rules origin originKeys p openings atOrigin] at opened
    obtain ⟨initial, initialAt, rfl⟩ := Option.map_eq_some_iff.mp opened
    exact ⟨fallback_valid initialAt, fallback_valid initialAt⟩
  · have later : origin.height < p.height :=
      Nat.lt_of_le_of_ne (boundarySets_origin_le opened) (Ne.symm atOrigin)
    obtain ⟨_, _, _, -, -, -, -, first, -, second⟩ := boundary_after_origin later opened
    refine ⟨?_, decision_valid second⟩
    split at first
    · exact fallback_valid first
    · exact (openValidators_checked first).2.2

private theorem segmentSet_valid {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {seg : Segment} {height : Nat} {members : List Member}
    (selected : segmentSet rules origin originKeys seg height = some members) :
    validMembers rules.committee members = true := by
  obtain ⟨sets, opened⟩ := segmentSet_boundary selected
  have valid := boundarySets_valid opened
  simp only [segmentSet, opened, Option.bind_eq_bind, Option.bind_some] at selected
  split at selected
  · cases selected; exact valid.1
  · split at selected
    · cases selected; exact valid.2
    · split at selected
      · obtain ⟨_, -, decided⟩ := Option.bind_eq_some_iff.mp selected
        exact decision_valid decided
      · contradiction

private theorem acceptBlocks_height {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)} :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash},
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      ∀ (index : Nat) (inRange : index < blocks.length),
        blocks[index].header.height = height + index
  | [], _, _, _, _, inRange => absurd inRange (Nat.not_lt_zero _)
  | head :: rest, height, previous, accepted, index, inRange => by
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq] at accepted
    cases index with
    | zero => exact accepted.1.1
    | succ index =>
      have := acceptBlocks_height accepted.2 index (by simpa using inRange)
      simp only [List.getElem_cons_succ]
      omega

/-- In an accepted walk above the origin, each block's header opens at its hash, and each later
block links to the hash of the block before it. -/
private theorem acceptBlocks_links {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)} :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash},
      origin.height < height →
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      ∀ (index : Nat) (inRange : index < blocks.length),
        rules.openCometHeader blocks[index].cometHash = some blocks[index].header ∧
        ∀ (next : index + 1 < blocks.length),
          blocks[index + 1].header.lastBlockHash = some blocks[index].cometHash
  | [], _, _, _, _, _, inRange => absurd inRange (Nat.not_lt_zero _)
  | head :: rest, height, previous, later, accepted, index, inRange => by
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq] at accepted
    obtain ⟨⟨atHeight, headOk⟩, restOk⟩ := accepted
    cases index with
    | zero =>
      refine ⟨(acceptBlock_iff.mp headOk).1, fun next ↦ ?_⟩
      cases rest with
      | nil => simp at next
      | cons second more =>
        simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq] at restOk
        obtain ⟨⟨secondAt, secondOk⟩, -⟩ := restOk
        have link := (acceptBlock_iff.mp secondOk).2.1
        rw [secondAt, ite_eq_right (by omega)] at link
        exact link
    | succ index =>
      have := acceptBlocks_links (Nat.lt_succ_of_lt later) restOk index (by simpa using inRange)
      simpa using this

private theorem acceptBlocks_mem {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)} :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash},
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      ∀ blk ∈ blocks, ∃ before terminal,
        acceptBlock rules verify chainId origin set before terminal blk = true
  | [], _, _, _, _, absent => nomatch absent
  | head :: rest, height, previous, accepted, blk, landed => by
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq] at accepted
    rcases List.mem_cons.mp landed with rfl | inRest
    · exact ⟨_, _, accepted.1.2⟩
    · exact acceptBlocks_mem accepted.2 blk inRest

/-- The walk reads its set function only at the heights from its start to one past its end. -/
private theorem acceptBlocks_congr {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set other : Nat → Option (List Member)} :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash},
      (∀ k, height ≤ k → k ≤ height + blocks.length → other k = set k) →
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      acceptBlocks rules verify chainId origin other height previous blocks = true
  | [], _, _, _, _ => rfl
  | head :: rest, height, previous, agree, accepted => by
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq, List.length_cons] at accepted agree ⊢
    obtain ⟨⟨atHeight, headOk⟩, restOk⟩ := accepted
    refine ⟨⟨atHeight, ?_⟩, acceptBlocks_congr (fun k lower upper ↦ agree k (by omega)
      (by omega)) restOk⟩
    unfold acceptBlock at headOk ⊢
    rw [agree _ (by omega) (by omega), agree _ (by omega) (by omega)]
    exact headOk

/-- Two set functions that list the same valid sets, each in its own order, accept the same block
when the hash binds the two lists they give a height. -/
private theorem acceptBlock_perm {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {set other : Nat → Option (List Member)} {previous : Hash}
    {terminal : Bool} {blk : SegmentBlock}
    (binds : ∀ {k members others}, set k = some members → other k = some others →
      (rules.hashValidatorSet members = rules.hashValidatorSet others ↔ members.Perm others))
    (otherValid : ∀ {k members}, other k = some members →
      validMembers rules.committee members = true)
    (current : Option.Rel List.Perm (set blk.header.height) (other blk.header.height))
    (next : Option.Rel List.Perm (set (blk.header.height + 1)) (other (blk.header.height + 1)))
    (accepted : acceptBlock rules verify chainId origin set previous terminal blk = true) :
    acceptBlock rules verify chainId origin other previous terminal blk = true := by
  obtain ⟨opens, link, signers, successors, atCurrent, atNext, currentHash, nextHash, checked⟩ :=
    acceptBlock_iff.mp accepted
  generalize atOther : other blk.header.height = listed at current
  generalize nextOther : other (blk.header.height + 1) = nextListed at next
  rw [atCurrent] at current
  rw [atNext] at next
  cases current with | some samePerm =>
  cases next with | some nextPerm =>
  refine acceptBlock_iff.mpr ⟨opens, link, _, _, atOther, nextOther,
    currentHash.trans ((binds atCurrent atOther).mpr samePerm),
    nextHash.trans ((binds atNext nextOther).mpr nextPerm), ?_⟩
  unfold checkRequiredCommit at checked ⊢
  rename_i listedCurrent listedNext
  have sameRequired : commitRequired terminal listedCurrent listedNext =
      commitRequired terminal signers successors := by
    unfold commitRequired
    rw [show sameSigningSet listedCurrent listedNext = sameSigningSet signers successors from
      Bool.eq_iff_iff.mpr (by
        simp only [sameSigningSet_iff, samePerm.mem_iff, nextPerm.mem_iff])]
  rw [sameRequired]
  split
  next required =>
    rw [ite_eq_left required] at checked
    obtain ⟨commit, has, commitValid⟩ := (Option.any_eq_true _ _).mp checked
    rw [has]
    exact validCommit_perm (otherValid atOther) samePerm commitValid
  next => rfl

private theorem acceptBlocks_perm {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set other : Nat → Option (List Member)}
    (binds : ∀ {k members others}, set k = some members → other k = some others →
      (rules.hashValidatorSet members = rules.hashValidatorSet others ↔ members.Perm others))
    (otherValid : ∀ {k members}, other k = some members →
      validMembers rules.committee members = true) :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash},
      (∀ k, height ≤ k → k ≤ height + blocks.length → Option.Rel List.Perm (set k) (other k)) →
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      acceptBlocks rules verify chainId origin other height previous blocks = true
  | [], _, _, _, _ => rfl
  | head :: rest, height, previous, agree, accepted => by
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq, List.length_cons] at accepted agree ⊢
    obtain ⟨⟨atHeight, headOk⟩, restOk⟩ := accepted
    exact ⟨⟨atHeight, acceptBlock_perm binds otherValid (agree _ (by omega) (by omega))
      (agree _ (by omega) (by omega)) headOk⟩, acceptBlocks_perm binds otherValid
      (fun k lower upper ↦ agree k (by omega) (by omega)) restOk⟩

private theorem acceptBlock_relax {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)}
    {previous : Hash} {blk : SegmentBlock} (terminal : Bool)
    (accepted : acceptBlock rules verify chainId origin set previous true blk = true) :
    acceptBlock rules verify chainId origin set previous terminal blk = true := by
  obtain ⟨opens, link, current, next, atCurrent, atNext, currentHash, nextHash, checked⟩ :=
    acceptBlock_iff.mp accepted
  exact acceptBlock_iff.mpr ⟨opens, link, current, next, atCurrent, atNext, currentHash,
    nextHash, checkRequiredCommit_relax terminal checked⟩

private theorem acceptBlocks_cons {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)}
    {height : Nat} {previous : Hash} {blk : SegmentBlock} {rest : List SegmentBlock} :
    acceptBlocks rules verify chainId origin set height previous (blk :: rest) =
      (blk.header.height == height &&
        acceptBlock rules verify chainId origin set previous rest.isEmpty blk &&
        acceptBlocks rules verify chainId origin set (height + 1) blk.cometHash rest) := rfl

/-- Accepted walks join when the second starts after the first's last block. -/
private theorem acceptBlocks_append {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {set : Nat → Option (List Member)}
    {more : List SegmentBlock} :
    ∀ {blocks : List SegmentBlock} {height : Nat} {previous : Hash} {last : SegmentBlock},
      blocks.getLast? = some last →
      acceptBlocks rules verify chainId origin set height previous blocks = true →
      acceptBlocks rules verify chainId origin set (height + blocks.length) last.cometHash more =
        true →
      acceptBlocks rules verify chainId origin set height previous (blocks ++ more) = true
  | [], _, _, _, isLast, _, _ => by simp at isLast
  | [head], height, previous, last, isLast, accepted, rest => by
    simp only [List.getLast?_singleton, Option.some.injEq] at isLast
    subst isLast
    simp only [acceptBlocks, Bool.and_eq_true, beq_iff_eq, List.isEmpty_nil, List.cons_append,
      List.nil_append, List.length_singleton, and_true] at accepted rest ⊢
    exact ⟨⟨accepted.1, acceptBlock_relax _ accepted.2⟩, rest⟩
  | head :: second :: tail, height, previous, last, isLast, accepted, rest => by
    rw [List.getLast?_cons_cons] at isLast
    rw [List.cons_append, acceptBlocks_cons, show ((second :: tail) ++ more).isEmpty =
      (second :: tail).isEmpty by simp]
    rw [acceptBlocks_cons] at accepted
    simp only [Bool.and_eq_true, beq_iff_eq] at accepted ⊢
    obtain ⟨⟨atHeight, headOk⟩, restOk⟩ := accepted
    refine ⟨⟨atHeight, headOk⟩, acceptBlocks_append isLast restOk ?_⟩
    rw [show height + 1 + (second :: tail).length = height + (head :: second :: tail).length by
      simp only [List.length_cons]; omega]
    exact rest

/-- Appending blocks leaves the sets at heights up to two past the last original block. -/
private theorem segmentSet_append_left {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {seg : Segment} {more : List SegmentBlock} {height : Nat}
    (within : height ≤ seg.checkpoint.height + seg.blocks.length + 2) :
    segmentSet rules origin originKeys ⟨seg.checkpoint, seg.openings, seg.blocks ++ more⟩ height =
      segmentSet rules origin originKeys seg height := by
  unfold segmentSet
  dsimp only
  by_cases late : seg.checkpoint.height + 2 < height
  · rw [List.getElem?_append_left (by omega)]
  · simp only [late, ite_false]

/-- Past the joining checkpoint's p + 2, the joined landing reads the second landing's blocks. -/
private theorem segmentSet_append_right {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {seg next : Segment} {height : Nat} {sets nextSets : BoundarySets}
    (opened : boundarySets rules origin originKeys seg.checkpoint seg.openings = some sets)
    (nextOpened : boundarySets rules origin originKeys next.checkpoint next.openings =
      some nextSets)
    (joined : next.checkpoint.height = seg.checkpoint.height + seg.blocks.length)
    (late : next.checkpoint.height + 2 < height) :
    segmentSet rules origin originKeys ⟨seg.checkpoint, seg.openings, seg.blocks ++ next.blocks⟩
      height = segmentSet rules origin originKeys next height := by
  simp only [segmentSet, opened, nextOpened, Option.bind_eq_bind, Option.bind_some]
  rw [ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_left (by omega),
    ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_left late,
    List.getElem?_append_right (by omega),
    show height - seg.checkpoint.height - 3 - seg.blocks.length =
      height - next.checkpoint.height - 3 by omega]

private theorem segmentSet_boundary_sets {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {seg : Segment} {sets : BoundarySets}
    (opened : boundarySets rules origin originKeys seg.checkpoint seg.openings = some sets) :
    segmentSet rules origin originKeys seg (seg.checkpoint.height + 1) = some sets.first ∧
      segmentSet rules origin originKeys seg (seg.checkpoint.height + 2) = some sets.second := by
  simp [segmentSet, opened]

private theorem segmentSet_late {rules : BoundaryRules} {origin : GenerationOrigin}
    {originKeys : List Hash} {seg : Segment} {sets : BoundarySets} {height : Nat}
    (opened : boundarySets rules origin originKeys seg.checkpoint seg.openings = some sets)
    (late : seg.checkpoint.height + 2 < height) :
    segmentSet rules origin originKeys seg height =
      (seg.blocks[height - seg.checkpoint.height - 3]?).bind fun deciding ↦
        decision rules.committee (height - 2) deciding.input.snapshot deciding.input.anchor
          deciding.input.fallbackKeys := by
  simp only [segmentSet, opened, Option.bind_eq_bind, Option.bind_some]
  rw [ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_left late]

private theorem acceptSegment_walk {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash} {seg : Segment}
    (accepted : acceptSegment rules verify chainId origin originKeys seg = true) :
    acceptBlocks rules verify chainId origin (segmentSet rules origin originKeys seg)
      (seg.checkpoint.height + 1) seg.checkpoint.cometHash seg.blocks = true := by
  unfold acceptSegment at accepted
  simp only [Bool.and_eq_true] at accepted
  exact accepted.2

/-- An accepted segment fixes each block's height and binds its successor to its Comet hash. -/
theorem accepted_segment_block_at {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash} {seg : Segment}
    (accepted : acceptSegment rules verify chainId origin originKeys seg = true)
    {index : Nat} (within : index < seg.blocks.length) :
    seg.blocks[index].header.height = seg.checkpoint.height + 1 + index ∧
      ∀ (next : index + 1 < seg.blocks.length),
        seg.blocks[index + 1].header.lastBlockHash = some seg.blocks[index].cometHash := by
  have walk := acceptSegment_walk accepted
  have originLe := (accepted_segment_boundary accepted).1
  exact ⟨acceptBlocks_height walk index within,
    (acceptBlocks_links (by omega) walk index within).2⟩

/-- A landing that starts at the checkpoint an accepted landing leaves starts at its last height. -/
private theorem joined_height {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {first second : Segment}
    (accepted : acceptSegment rules verify chainId origin originKeys first = true)
    (joined : terminalCheckpoint first = some second.checkpoint) :
    second.checkpoint.height = first.checkpoint.height + first.blocks.length := by
  obtain ⟨last, isLast, checkpointIs⟩ := Option.map_eq_some_iff.mp joined
  obtain ⟨-, _, _, blocks, -⟩ := accepted_segment_boundary accepted
  have nonempty : 0 < first.blocks.length := by rw [blocks]; simp
  rw [List.getLast?_eq_getElem?, List.getElem?_eq_getElem (by omega)] at isLast
  have lastAt := acceptBlocks_height (acceptSegment_walk accepted) (first.blocks.length - 1)
    (by omega)
  rw [Option.some.inj isLast] at lastAt
  rw [← checkpointIs]
  dsimp only
  omega

/-- Joining two landings reads no set that neither of them reads. -/
private theorem setsRead_join {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {first second : Segment}
    {rest : List Segment} {members : List Member}
    (firstAccepted : acceptSegment rules verify chainId origin originKeys first = true)
    (secondAccepted : acceptSegment rules verify chainId origin originKeys second = true)
    (joined : terminalCheckpoint first = some second.checkpoint)
    (read : setsRead rules origin originKeys
      (⟨first.checkpoint, first.openings, first.blocks ++ second.blocks⟩ :: rest) members) :
    setsRead rules origin originKeys (first :: second :: rest) members := by
  obtain ⟨seg, listed, reads⟩ := read
  rcases List.mem_cons.mp listed with rfl | inRest
  · have atJoin := joined_height firstAccepted joined
    obtain ⟨-, _, _, -, _, opened⟩ := accepted_segment_boundary firstAccepted
    obtain ⟨-, _, _, -, _, nextOpened⟩ := accepted_segment_boundary secondAccepted
    rcases reads with current | next | ⟨height, atHeight⟩
    · exact ⟨first, List.mem_cons_self, .inl current⟩
    · exact ⟨first, List.mem_cons_self, .inr (.inl next)⟩
    · by_cases late : second.checkpoint.height + 2 < height
      · rw [segmentSet_append_right opened nextOpened atJoin late] at atHeight
        exact ⟨second, List.mem_cons_of_mem _ List.mem_cons_self, .inr (.inr ⟨height, atHeight⟩)⟩
      · rw [segmentSet_append_left (by omega)] at atHeight
        exact ⟨first, List.mem_cons_self, .inr (.inr ⟨height, atHeight⟩)⟩
  · exact ⟨seg, List.mem_cons_of_mem _ (List.mem_cons_of_mem _ inRest), reads⟩

/-- Composition across landings. Let accepted landing B start at the checkpoint that accepted
landing A leaves at its terminal block p. Then B's boundary sets for p, p + 1 and p + 2 are the ones
A's set function gives there, and A and B join into one accepted landing over (p0,h]. B opens the
set for p, and unless p = o + 1 the set for p + 1, from a header hash, so it can list their members
in another order than A. A landing that starts at o or o + 1 takes the set for its first block from
the key list that it opens for the origin's fallback key hash. That list, `originKeys`, is the same
for both landings.

`setHashBinds` is a cryptographic premise, about the sets these two landings read. `postStateOpening`
is an execution premise: the decision words opened at the terminal block's height and EL hash are
those its execution produced. -/
theorem accepted_landings_join {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash}
    {first second : Segment}
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys [first, second]))
    (postStateOpening : ∀ last ∈ first.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (firstAccepted : acceptSegment rules verify chainId origin originKeys first = true)
    (secondAccepted : acceptSegment rules verify chainId origin originKeys second = true)
    (joined : terminalCheckpoint first = some second.checkpoint) :
    ∃ sets, boundarySets rules origin originKeys second.checkpoint second.openings = some sets ∧
      Option.Rel List.Perm sets.parent
        (segmentSet rules origin originKeys first second.checkpoint.height) ∧
      Option.Rel List.Perm (some sets.first)
        (segmentSet rules origin originKeys first (second.checkpoint.height + 1)) ∧
      segmentSet rules origin originKeys first (second.checkpoint.height + 2) = some sets.second ∧
      acceptSegment rules verify chainId origin originKeys
        ⟨first.checkpoint, first.openings, first.blocks ++ second.blocks⟩ = true := by
  obtain ⟨last, isLast, checkpointIs⟩ := Option.map_eq_some_iff.mp joined
  have pAt : second.checkpoint.height = last.header.height := by rw [← checkpointIs]
  have pEl : second.checkpoint.elHash = last.elHash := by rw [← checkpointIs]
  have pComet : second.checkpoint.cometHash = last.cometHash := by rw [← checkpointIs]
  obtain ⟨firstFrom, _, _, firstBlocks, firstSets, firstOpened⟩ := accepted_segment_boundary firstAccepted
  obtain ⟨-, _, _, secondBlocks, sets, opened⟩ := accepted_segment_boundary secondAccepted
  have firstWalk := acceptSegment_walk firstAccepted
  have secondWalk := acceptSegment_walk secondAccepted
  have nonempty : 0 < first.blocks.length := by rw [firstBlocks]; simp
  have atJoin := joined_height firstAccepted joined
  have lastIndex : first.blocks[first.blocks.length - 1]? = some last := by
    rw [← List.getLast?_eq_getElem?]; exact isLast
  rw [List.getElem?_eq_getElem (by omega)] at lastIndex
  have firstReads : ∀ {height members}, segmentSet rules origin originKeys first height =
      some members → setsRead rules origin originKeys [first, second] members :=
    fun atHeight ↦ ⟨first, List.mem_cons_self, .inr (.inr ⟨_, atHeight⟩)⟩
  have secondReads : ∀ {members}, members = second.openings.current ∨
      members = second.openings.next ∨
      (∃ height, segmentSet rules origin originKeys second height = some members) →
      setsRead rules origin originKeys [first, second] members :=
    fun reads ↦ ⟨second, List.mem_cons_of_mem _ List.mem_cons_self, reads⟩
  obtain ⟨_, _, lastOk⟩ := acceptBlocks_mem firstWalk last
    (Option.some.inj lastIndex ▸ List.getElem_mem (by omega))
  obtain ⟨lastOpens, -, current, next, atCurrent, atNext, currentHash, nextHash, -⟩ :=
    acceptBlock_iff.mp lastOk
  obtain ⟨header, input, parent, headerAt, -, parentAt, parentIs, firstAt, inputAt, secondAt⟩ :=
    boundary_after_origin (by omega) opened
  rw [pComet, lastOpens] at headerAt
  obtain rfl := Option.some.inj headerAt
  rw [pAt, pEl, postStateOpening last isLast] at inputAt
  obtain rfl := Option.some.inj inputAt
  have sameParent : parent.Perm current := by
    obtain ⟨parentRead, parentHash, parentValid⟩ := openValidators_checked parentAt
    exact (setHashBinds _ _ (secondReads (.inl parentRead)) (firstReads atCurrent) parentValid
      (segmentSet_valid atCurrent)).mp (parentHash.trans currentHash)
  have atSuccessor : Option.Rel List.Perm (some sets.first)
      (segmentSet rules origin originKeys first (second.checkpoint.height + 1)) := by
    by_cases atStart : second.checkpoint.height = origin.height + 1
    · rw [ite_eq_left atStart] at firstAt
      have firstAtOrigin : first.checkpoint.height = origin.height := by omega
      have initialSets := firstOpened
      rw [boundary_origin rules origin originKeys _ _ firstAtOrigin] at initialSets
      obtain ⟨initial, initialAt, setsIs⟩ := Option.map_eq_some_iff.mp initialSets
      rw [show second.checkpoint.height + 1 = first.checkpoint.height + 2 by omega,
        (segmentSet_boundary_sets firstOpened).2, ← setsIs]
      rw [initialAt] at firstAt
      rw [firstAt]
      exact .some (.refl _)
    · rw [ite_eq_right atStart] at firstAt
      obtain ⟨firstRead, firstHash, firstValid⟩ := openValidators_checked firstAt
      rw [pAt, atNext]
      exact .some ((setHashBinds _ _ (secondReads (.inr (.inl firstRead))) (firstReads atNext)
        firstValid (segmentSet_valid atNext)).mp (firstHash.trans nextHash))
  have atSecond : segmentSet rules origin originKeys first (second.checkpoint.height + 2) =
      some sets.second := by
    rw [segmentSet_late firstOpened (by omega),
      show second.checkpoint.height + 2 - first.checkpoint.height - 3 = first.blocks.length - 1 by
        omega, List.getElem?_eq_getElem (by omega), Option.some.inj lastIndex]
    simpa [pAt] using secondAt
  refine ⟨sets, opened, by rw [parentIs, pAt, atCurrent]; exact .some sameParent, atSuccessor,
    atSecond, ?_⟩
  have secondBoundary := segmentSet_boundary_sets opened
  unfold acceptSegment
  dsimp only
  rw [show (first.blocks ++ second.blocks).isEmpty = false by rw [firstBlocks]; rfl,
    Bool.not_false, Bool.true_and]
  refine acceptBlocks_append isLast
    (acceptBlocks_congr (fun k _ upper ↦ segmentSet_append_left (by omega)) firstWalk) ?_
  rw [show first.checkpoint.height + 1 + first.blocks.length = second.checkpoint.height + 1 by
    omega, ← pComet]
  have samePerm : ∀ sets : Option (List Member), Option.Rel List.Perm sets sets
    | none => .none
    | some _ => .some (.refl _)
  refine acceptBlocks_perm (fun atSet atOther ↦ setHashBinds _ _
      (secondReads (.inr (.inr ⟨_, atSet⟩))) (setsRead_join firstAccepted secondAccepted joined
        ⟨_, List.mem_cons_self, .inr (.inr ⟨_, atOther⟩)⟩)
      (segmentSet_valid atSet) (segmentSet_valid atOther)) segmentSet_valid
    (fun k lower _ ↦ ?_) secondWalk
  by_cases late : second.checkpoint.height + 2 < k
  · rw [segmentSet_append_right firstOpened opened (by omega) late]
    exact samePerm _
  · rw [segmentSet_append_left (by omega)]
    rcases (show k = second.checkpoint.height + 1 ∨ k = second.checkpoint.height + 2 by omega)
      with rfl | rfl
    · rw [secondBoundary.1]
      exact atSuccessor
    · rw [atSecond, secondBoundary.2]
      exact samePerm _

private theorem find?_height {blocks : List SegmentBlock} {start : Nat} (index : Nat)
    (heights : ∀ (j : Nat) (inRange : j < blocks.length), blocks[j].header.height = start + j) :
    blocks.find? (·.header.height == start + index) = blocks[index]? := by
  by_cases inRange : index < blocks.length
  · rw [List.getElem?_eq_getElem inRange, List.find?_eq_some_iff_getElem]
    refine ⟨by simp [heights index inRange], index, inRange, rfl, fun j before ↦ ?_⟩
    simp only [heights j (by omega), Bool.not_eq_true', beq_eq_false_iff_ne]
    omega
  · rw [List.getElem?_eq_none (by omega), List.find?_eq_none]
    intro blk listed
    obtain ⟨j, small, rfl⟩ := List.mem_iff_getElem.mp listed
    simp only [heights j small, beq_iff_eq]
    omega

/-- From the origin, an accepted landing's set function is the 4.3 one over its own blocks'
post-states. -/
private theorem segmentSet_from_origin {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {origin : GenerationOrigin} {originKeys : List Hash} {seg : Segment}
    (accepted : acceptSegment rules verify chainId origin originKeys seg = true)
    (fromOrigin : seg.checkpoint.height = origin.height) :
    segmentSet rules origin originKeys seg =
      signingSet rules.committee origin originKeys (landedInput seg.blocks) := by
  funext height
  obtain ⟨-, -, -, -, sets, opened⟩ := accepted_segment_boundary accepted
  have initialSets := opened
  rw [boundary_origin rules origin originKeys _ _ fromOrigin] at initialSets
  obtain ⟨initial, initialAt, setsIs⟩ := Option.map_eq_some_iff.mp initialSets
  have boundary := segmentSet_boundary_sets opened
  rw [← setsIs, fromOrigin] at boundary
  have firstTwo := signingSet_first_two rules.committee origin originKeys (landedInput seg.blocks)
  rw [initialAt] at firstTwo
  by_cases late : origin.height + 2 < height
  · rw [segmentSet_late opened (by omega), fromOrigin]
    unfold signingSet
    rw [ite_eq_right (by omega), ite_eq_right (by omega)]
    have found := find?_height (height - origin.height - 3)
      (acceptBlocks_height (acceptSegment_walk accepted))
    rw [show seg.checkpoint.height + 1 + (height - origin.height - 3) = height - 2 by omega]
      at found
    simp only [landedInput, found, Option.bind_eq_bind]
    cases seg.blocks[height - origin.height - 3]? <;> rfl
  · rcases (show height ≤ origin.height ∨ height = origin.height + 1 ∨ height = origin.height + 2 by
      omega) with below | rfl | rfl
    · simp only [segmentSet, opened, Option.bind_eq_bind, Option.bind_some, signingSet]
      rw [ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_right (by omega),
        ite_eq_left below]
    · rw [boundary.1, firstTwo.1]
    · rw [boundary.2, firstTwo.2]

/-- Consecutive accepted landings join into one accepted landing over all their blocks. -/
private theorem run_joins {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} :
    ∀ {run : List Segment} {start : Segment},
      rules.SetHashBinds (setsRead rules origin originKeys (start :: run)) →
      (∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
        rules.openParentDecision last.header.height last.elHash = some last.input) →
      consecutive (start :: run) = true →
      (∀ seg ∈ start :: run, acceptSegment rules verify chainId origin originKeys seg = true) →
      acceptSegment rules verify chainId origin originKeys
        ⟨start.checkpoint, start.openings, (start :: run).flatMap Segment.blocks⟩ = true ∧
      ∀ members, setsRead rules origin originKeys
        [⟨start.checkpoint, start.openings, (start :: run).flatMap Segment.blocks⟩] members →
          setsRead rules origin originKeys (start :: run) members
  | [], start, _, _, _, accepted =>
    ⟨by simpa using accepted start List.mem_cons_self, fun _ read ↦ by simpa using read⟩
  | next :: rest, start, setHashBinds, postStateOpening, chained, accepted => by
    simp only [consecutive, Bool.and_eq_true, beq_iff_eq] at chained
    have startAccepted := accepted start List.mem_cons_self
    have nextAccepted := accepted next (List.mem_cons_of_mem _ List.mem_cons_self)
    have sub : ∀ {members}, setsRead rules origin originKeys [start, next] members →
        setsRead rules origin originKeys (start :: next :: rest) members :=
      fun ⟨seg, listed, reads⟩ ↦ ⟨seg, List.mem_append_left rest listed, reads⟩
    obtain ⟨-, -, -, -, -, merged⟩ := accepted_landings_join
      (fun _ _ read otherRead ↦ setHashBinds _ _ (sub read) (sub otherRead))
      (postStateOpening start List.mem_cons_self) startAccepted nextAccepted chained.1
    obtain ⟨-, nextHead, nextRest, nextBlocks, -⟩ := accepted_segment_boundary nextAccepted
    have sameLast : (start.blocks ++ next.blocks).getLast? = next.blocks.getLast? := by
      rw [List.getLast?_append]
      cases nextLast : next.blocks.getLast? with
      | none => simp [nextBlocks] at nextLast
      | some _ => rfl
    have sameTerminal : terminalCheckpoint ⟨start.checkpoint, start.openings,
        start.blocks ++ next.blocks⟩ = terminalCheckpoint next := by
      unfold terminalCheckpoint
      dsimp only
      rw [sameLast]
    have split := fun {members} ↦ setsRead_join (rest := rest) (members := members) startAccepted
      nextAccepted chained.1
    have joined := run_joins (verify := verify) (chainId := chainId) (origin := origin)
      (originKeys := originKeys) (run := rest)
      (start := ⟨start.checkpoint, start.openings, start.blocks ++ next.blocks⟩)
      (fun _ _ read otherRead ↦ setHashBinds _ _ (split read) (split otherRead)) ?_ ?_ ?_
    · simp only [List.flatMap_cons, List.append_assoc] at joined ⊢
      exact ⟨joined.1, fun _ read ↦ split (joined.2 _ read)⟩
    · intro seg listed last isLast
      rcases List.mem_cons.mp listed with same | inRest
      · rw [same, sameLast] at isLast
        exact postStateOpening next (List.mem_cons_of_mem _ List.mem_cons_self) last isLast
      · exact postStateOpening seg (List.mem_cons_of_mem _ (List.mem_cons_of_mem _ inRest))
          last isLast
    · cases rest with
      | nil => rfl
      | cons third _ =>
        simp only [consecutive, Bool.and_eq_true, beq_iff_eq] at chained ⊢
        exact ⟨sameTerminal.trans chained.2.1, chained.2.2⟩
    · intro seg listed
      rcases List.mem_cons.mp listed with same | inRest
      · rw [same]; exact merged
      · exact accepted seg (List.mem_cons_of_mem _ (List.mem_cons_of_mem _ inRest))

/-- Across consecutive accepted landings from the generation origin o, every landed block's
validator hashes commit the sets `PerBlockCommittee.signingSet` gives it and its successor,
with each decision read from the landed blocks' own post-states, and the block is an ancestor,
through last-block hashes, of a landed block whose commit carries more than two-thirds of that
block's own 4.3 signing set. The premises are those of `accepted_landings_join`, over the sets the
run's landings read. -/
theorem landed_run_covered {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {start : Segment} {run : List Segment}
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys (start :: run)))
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run, acceptSegment rules verify chainId origin originKeys seg = true)
    {blk : SegmentBlock} (landed : blk ∈ (start :: run).flatMap Segment.blocks) :
    coveredByCommit rules verify chainId
      (signingSet rules.committee origin originKeys
        (landedInput ((start :: run).flatMap Segment.blocks)))
      ((start :: run).flatMap Segment.blocks) blk := by
  have joined := (run_joins setHashBinds postStateOpening chained accepted).1
  exact segmentSet_from_origin joined fromOrigin ▸ accepted_landing_covered joined landed

/-- Every set that `PerBlockCommittee.signingSet` gives over a landed run's own post-states is one
that a landing of the run reads. The premises are those of `accepted_landings_join`. -/
theorem landed_sets_read {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {start : Segment} {run : List Segment}
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys (start :: run)))
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run, acceptSegment rules verify chainId origin originKeys seg = true)
    {height : Nat} {members : List Member}
    (signs : signingSet rules.committee origin originKeys
      (landedInput ((start :: run).flatMap Segment.blocks)) height = some members) :
    setsRead rules origin originKeys (start :: run) members := by
  have joined := run_joins setHashBinds postStateOpening chained accepted
  rw [← segmentSet_from_origin joined.1 fromOrigin] at signs
  exact joined.2 _ ⟨_, List.mem_cons_self, .inr (.inr ⟨height, signs⟩)⟩

/-- Across consecutive accepted landings from the generation origin o, the landed blocks form one
hash chain: the block at index i is at height o + 1 + i, its Comet header opens at its hash, and
the next block's last_block_id holds that hash. The premises are those of
`accepted_landings_join`. -/
theorem landed_run_chain {rules : BoundaryRules} {verify : VerifyVote} {chainId : String}
    {origin : GenerationOrigin} {originKeys : List Hash} {start : Segment} {run : List Segment}
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys (start :: run)))
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run, acceptSegment rules verify chainId origin originKeys seg = true) :
    ∀ (index : Nat) (inRange : index < ((start :: run).flatMap Segment.blocks).length),
      ((start :: run).flatMap Segment.blocks)[index].header.height = origin.height + 1 + index ∧
      rules.openCometHeader ((start :: run).flatMap Segment.blocks)[index].cometHash =
        some ((start :: run).flatMap Segment.blocks)[index].header ∧
      ∀ (next : index + 1 < ((start :: run).flatMap Segment.blocks).length),
        ((start :: run).flatMap Segment.blocks)[index + 1].header.lastBlockHash =
          some ((start :: run).flatMap Segment.blocks)[index].cometHash := by
  intro index inRange
  have walk := acceptSegment_walk (run_joins setHashBinds postStateOpening chained accepted).1
  dsimp only at walk
  rw [fromOrigin] at walk
  have heights := acceptBlocks_height walk index inRange
  exact ⟨by omega, acceptBlocks_links (by omega) walk index inRange⟩

end Etna.Design.LandingSegment
