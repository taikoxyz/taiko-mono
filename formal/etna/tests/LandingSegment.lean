import EtnaProofs.LandingSegment

namespace Etna.LandingSegmentRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment

set_option maxRecDepth 20000

private def a : Hash := compressedKey 2 17
private def b : Hash := compressedKey 2 19
private def c : Hash := compressedKey 3 23

private def committeeRules : Rules :=
  ⟨fun _ ↦ true, fun keys ↦ if keys = [a] then 10 else if keys = [c] then 11 else 12⟩
private def origin : GenerationOrigin := ⟨40, 100, 200, 10, ⟨1152⟩⟩

private def initial : List Member := [⟨a, 1⟩]
private def candidate : List Member := [⟨b, 3⟩]
private def anchored : List Member := [⟨c, 1⟩]

/-- A fresh snapshot whose single seat is b with power 3. -/
private def freshAt (height : Nat) : DecisionInput :=
  ⟨⟨height, 120, packSnapshotSeat 2 19 3 :: List.replicate 127 default⟩, ⟨120, 11⟩, [c]⟩
/-- A stale snapshot: the anchor's fallback key c signs instead. -/
private def stale : DecisionInput :=
  ⟨⟨0, 120, packSnapshotSeat 2 19 3 :: List.replicate 127 default⟩, ⟨120, 11⟩, [c]⟩

/-- An injective encoding of valid sets, standing in for the stock validator-set hash. -/
private def setHash : List Member → Hash
  | [] => 0
  | member :: rest => member.key + 4 * 2^256 * (member.power + 2^61 * setHash rest)

private theorem power_le_sum : ∀ {members : List Member} {member : Member},
    member ∈ members → member.power ≤ (members.map Member.power).sum
  | [], _, absent => nomatch absent
  | head :: rest, member, listed => by
    simp only [List.map_cons, List.sum_cons]
    rcases List.mem_cons.mp listed with same | inRest
    · rw [same]; omega
    · have := power_le_sum inRest; omega

private theorem valid_bounded {members : List Member}
    (valid : validMembers committeeRules members = true) :
    ∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61 := by
  simp only [validMembers, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at valid
  intro member listed
  have own := valid.2 member listed
  simp only [validKey, limit256, Bool.and_eq_true, bne_iff_ne, ne_eq, Bool.or_eq_true,
    beq_iff_eq] at own
  have keyPrefix : member.key / 2^256 < 4 := by
    rcases own.2.1.1 with keyPrefix | keyPrefix <;> rw [keyPrefix] <;> decide
  refine ⟨Nat.mul_comm 4 _ ▸ (Nat.div_lt_iff_lt_mul (Nat.two_pow_pos 256)).mp keyPrefix,
    Nat.pos_of_ne_zero own.1, Nat.lt_of_le_of_lt
      (Nat.le_trans (power_le_sum listed) valid.1.2.2.2) (by decide)⟩

/-- Equal numbers written as `low + base * high` with each `low` below `base` have equal parts. -/
private theorem digits {low other high otherHigh base : Nat} (lowBound : low < base)
    (otherBound : other < base) (same : low + base * high = other + base * otherHigh) :
    low = other ∧ high = otherHigh := by
  have pos : 0 < base := Nat.lt_of_le_of_lt (Nat.zero_le _) lowBound
  have mod := congrArg (· % base) same
  have div := congrArg (· / base) same
  simp only [Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt lowBound, Nat.mod_eq_of_lt otherBound]
    at mod
  simp only [Nat.add_mul_div_left _ _ pos, Nat.div_eq_of_lt lowBound,
    Nat.div_eq_of_lt otherBound, Nat.zero_add] at div
  exact ⟨mod, div⟩

private theorem setHash_injective_bounded : ∀ {members others : List Member},
    (∀ member ∈ members, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61) →
    (∀ member ∈ others, member.key < (4 * 2^256) ∧ 0 < member.power ∧ member.power < 2^61) →
    setHash members = setHash others → members = others
  | [], [], _, _, _ => rfl
  | [], other :: _, _, bounds, same => by
    have bound := bounds other List.mem_cons_self
    have parts := digits (base := (4 * 2^256)) (high := 0) (Nat.mul_pos (by decide) (Nat.two_pow_pos 256)) bound.1 same
    have powers := digits (base := 2^61) (high := 0) (Nat.two_pow_pos 61) bound.2.2 parts.2
    exact absurd powers.1 (Nat.ne_of_lt bound.2.1)
  | member :: _, [], bounds, _, same => by
    have bound := bounds member List.mem_cons_self
    have parts := digits (otherHigh := 0) bound.1 (Nat.mul_pos (by decide) (Nat.two_pow_pos 256)) same
    have powers := digits (otherHigh := 0) bound.2.2 (Nat.two_pow_pos 61) parts.2
    exact absurd powers.1 (Nat.ne_of_gt bound.2.1)
  | ⟨key, power⟩ :: rest, ⟨otherKey, otherPower⟩ :: others, bounds, otherBounds, same => by
    have own := bounds _ List.mem_cons_self
    have other := otherBounds _ List.mem_cons_self
    have parts := digits own.1 other.1 same
    have powers := digits own.2.2 other.2.2 parts.2
    dsimp only at parts powers
    rw [parts.1, powers.1, setHash_injective_bounded
      (fun m listed ↦ bounds m (List.mem_cons_of_mem _ listed))
      (fun m listed ↦ otherBounds m (List.mem_cons_of_mem _ listed)) powers.2]

/-- The fixture hash satisfies the composition theorems' cryptographic premise. -/
private theorem setHash_injective (members others : List Member)
    (valid : validMembers committeeRules members = true)
    (otherValid : validMembers committeeRules others = true)
    (same : setHash members = setHash others) : members = others :=
  setHash_injective_bounded (valid_bounded valid) (valid_bounded otherValid) same

private def chainId := "etna-generation-0"
private def verify : VerifyVote := fun domain vote ↦ domain == chainId && vote.signature == [38]

private def commitBy (key : Hash) (height : Nat) : Commit :=
  ⟨height, 0, ⟨700 + height, 1, 900⟩, [⟨key, 2, height, 0, some ⟨700 + height, 1, 900⟩, 92, [38]⟩]⟩

/-- Block `height` has Comet hash 700 + height and EL hash 600 + height. -/
private def block (height : Nat) (link : Option Hash) (current next : List Member)
    (input : DecisionInput) (commit : Option Commit) : SegmentBlock :=
  ⟨700 + height, 600 + height, ⟨height, link, setHash current, setHash next⟩, input, commit⟩

/-- Headers open at their hashes; the post-state opening returns each block's own input. -/
private def rulesFor (known : List SegmentBlock) : BoundaryRules :=
  ⟨committeeRules, fun hash ↦ (known.find? (·.cometHash == hash)).map (·.header),
    fun height hash ↦
      (known.find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map (·.input),
    setHash⟩

private def accepts (known : List SegmentBlock) (seg : Segment) : Bool :=
  acceptSegment (rulesFor known) verify chainId origin [a] seg

private def atOrigin (blocks : List SegmentBlock) : Segment := ⟨⟨40, 0, 0⟩, ⟨[], []⟩, blocks⟩

-- (40,46]: the origin's keys sign 41 and 42, the candidate 43 and 44, and the anchor's
-- fallback key 45 through 47. Commits are needed at 42 and 44, where the next set differs,
-- and at the terminal block 46.
private def b41 := block 41 none initial initial (freshAt 41) none
private def b42 := block 42 (some 741) initial candidate (freshAt 42) (some (commitBy a 42))
private def b43 := block 43 (some 742) candidate candidate stale none
private def b44 := block 44 (some 743) candidate anchored stale (some (commitBy b 44))
private def b45 := block 45 (some 744) anchored anchored stale none
private def b46 := block 46 (some 745) anchored anchored stale (some (commitBy c 46))
private def landing : List SegmentBlock := [b41, b42, b43, b44, b45, b46]

-- Non-vacuity: a six-block landing with a candidate to fallback switch is accepted.
example : accepts landing (atOrigin landing) = true := by decide +kernel

-- The landing's sets are the 4.3 sets over its own post-states, and 41 is three links below 44.
example : landing.map (fun blk ↦
      segmentSet (rulesFor landing) origin [a] (atOrigin landing) blk.header.height) =
    landing.map (fun blk ↦
      signingSet committeeRules origin [a] (landedInput landing) blk.header.height) ∧
    followLinks (rulesFor landing) b44.header 3 = some b41.header ∧
    followLinks (rulesFor landing) b44.header 4 = none := by decide +kernel

-- Without the commit at the switch, with that block's commit signed by the set that signs
-- its successor, without the terminal commit, or with no blocks, the landing is rejected.
private def unsignedSwitch := [b41, b42, b43, { b44 with commit := none }, b45, b46]
private def nextSetSigns := [b41, b42, b43, { b44 with commit := some (commitBy c 44) }, b45, b46]
private def unsignedEnd := [b41, b42, b43, b44, b45, { b46 with commit := none }]
example : accepts unsignedSwitch (atOrigin unsignedSwitch) = false ∧
    accepts nextSetSigns (atOrigin nextSetSigns) = false ∧
    accepts unsignedEnd (atOrigin unsignedEnd) = false ∧
    accepts [] (atOrigin []) = false := by decide +kernel

/-- The walk with the trigger shifted to compare each block's set with its predecessor's. -/
private def shiftedBlocks (rules : BoundaryRules) (set : Nat → Option (List Member)) :
    Nat → Hash → List SegmentBlock → Bool
  | _, _, [] => true
  | height, previous, blk :: rest =>
    blk.header.height == height && rules.openCometHeader blk.cometHash == some blk.header &&
      blk.header.lastBlockHash ==
        (if height = origin.height + 1 then none else some previous) &&
      (match set height, set (height + 1) with
       | some current, some next =>
         blk.header.validatorsHash == rules.hashValidatorSet current &&
           blk.header.nextValidatorsHash == rules.hashValidatorSet next &&
           (if rest.isEmpty || (set (height - 1)).any (fun before ↦ !sameSigningSet before current)
            then blk.commit.any (validCommit rules.committee verify chainId height blk.cometHash current)
            else true)
       | _, _ => false) &&
      shiftedBlocks rules set (height + 1) blk.cometHash rest

-- Commits at 43 and 45, the first blocks of each new set, satisfy only the shifted trigger.
private def shifted := [b41, { b42 with commit := none }, { b43 with commit := some (commitBy b 43) },
  { b44 with commit := none }, { b45 with commit := some (commitBy c 45) }, b46]
example : shiftedBlocks (rulesFor shifted)
      (segmentSet (rulesFor shifted) origin [a] (atOrigin shifted)) 41 0 shifted = true ∧
    accepts shifted (atOrigin shifted) = false := by decide +kernel

-- The generation's first header has an empty last_block_id: accepted at p = o, and a
-- linked one is rejected there. At p = o + 1 the empty link is rejected and the linked one
-- accepted.
private def first := block 41 none initial initial (freshAt 41) (some (commitBy a 41))
private def firstLinked := { first with header.lastBlockHash := some 0 }
private def second := block 42 (some 741) initial candidate (freshAt 42) (some (commitBy a 42))
private def secondUnlinked := { second with header.lastBlockHash := none }
private def afterFirst (blk : SegmentBlock) : Segment := ⟨⟨41, 641, 741⟩, ⟨initial, []⟩, [blk]⟩
example : accepts [first] (atOrigin [first]) = true ∧
    accepts [firstLinked] (atOrigin [firstLinked]) = false ∧
    accepts [b41, second] (afterFirst second) = true ∧
    accepts [b41, secondUnlinked] (afterFirst secondUnlinked) = false := by decide +kernel

-- Two landings, (40,43] and (43,46]: the second starts at the checkpoint the first leaves,
-- and their concatenation is the landing above with an extra commit at 43.
private def b43Signed := { b43 with commit := some (commitBy b 43) }
private def firstLanding := atOrigin [b41, b42, b43Signed]
private def secondLanding : Segment := ⟨⟨43, 643, 743⟩, ⟨candidate, candidate⟩, [b44, b45, b46]⟩
private def bothLandings := [b41, b42, b43Signed, b44, b45, b46]

-- The threshold in RECOV-8-6a depends on voting power at the undecided height. If a waits
-- in FinalizeBlock(42) after its vote, it has all of 42's power but none of 43's. This checks
-- the committees and commits only. It does not simulate the ABCI wait.
example : accepts bothLandings firstLanding = true ∧
    segmentSet (rulesFor bothLandings) origin [a] firstLanding 42 = some initial ∧
    segmentSet (rulesFor bothLandings) origin [a] firstLanding 43 = some candidate ∧
    validCommit committeeRules verify chainId 42 742 initial (commitBy a 42) = true ∧
    validCommit committeeRules verify chainId 43 743 candidate (commitBy b 43) = true ∧
    signingMembers verify chainId initial (commitBy b 43) = [] := by decide +kernel

-- RECOV-8-6a.j. Without a's vote the other key must have strictly more than two thirds.
example : validCommit committeeRules verify chainId 42 742 [⟨a, 1⟩, ⟨b, 2⟩] (commitBy b 42) =
      false ∧
    validCommit committeeRules verify chainId 42 742 [⟨a, 1⟩, ⟨b, 3⟩] (commitBy b 42) =
      true := by decide +kernel

-- RECOV-8-6a.k. A failed block start at 42 leaves the snapshot stamped 41. The fallback key a
-- has no power at 43 but is needed again at 44 if its wait lasts that long.
private def backToFallback : List SegmentBlock :=
  let prior := { freshAt 41 with anchor := ⟨120, 10⟩, fallbackKeys := [a] }
  [{ b41 with input := prior }, { b42 with input := prior },
    block 43 (some 742) candidate initial prior (some (commitBy b 43))]

example : accepts backToFallback (atOrigin backToFallback) = true ∧
    signingSet committeeRules origin [a] (landedInput backToFallback) 43 = some candidate ∧
    signingSet committeeRules origin [a] (landedInput backToFallback) 44 = some initial ∧
    validCommit committeeRules verify chainId 44 744 initial (commitBy b 44) = false := by
  decide +kernel

example : accepts bothLandings secondLanding = true ∧
    consecutive [firstLanding, secondLanding] = true ∧
    consecutive [firstLanding, { secondLanding with checkpoint := ⟨43, 643, 742⟩ }] = false ∧
    accepts bothLandings (atOrigin bothLandings) = true := by decide +kernel

-- Every premise of the composition theorems holds here, so they apply: block 41 lies below
-- the commit of 42, signed by the origin's key set that 4.3 gives 41 and 42.
private theorem terminalsOpen : ∀ seg ∈ [firstLanding, secondLanding],
    ∀ last ∈ seg.blocks.getLast?,
      (rulesFor bothLandings).openParentDecision last.header.height last.elHash =
        some last.input := by
  intro seg listed last isLast
  rcases List.mem_cons.mp listed with same | listed
  · subst same
    obtain rfl : b43Signed = last := Option.some.inj isLast
    decide +kernel
  · rw [List.mem_singleton] at listed
    subst listed
    obtain rfl : b46 = last := Option.some.inj isLast
    decide +kernel

example : acceptSegment (rulesFor bothLandings) verify chainId origin [a]
    ⟨firstLanding.checkpoint, firstLanding.openings, bothLandings⟩ = true :=
  let ⟨_, _, _, _, _, joined⟩ := accepted_landings_join (verify := verify) (chainId := chainId)
    (origin := origin) (originKeys := [a]) (first := firstLanding) (second := secondLanding)
    setHash_injective (terminalsOpen _ List.mem_cons_self) (by decide +kernel)
    (by decide +kernel) rfl
  joined

example : coveredByCommit (rulesFor bothLandings) verify chainId
    (signingSet committeeRules origin [a] (landedInput bothLandings)) bothLandings b41 :=
  landed_run_covered (start := firstLanding) (run := [secondLanding]) setHash_injective
    terminalsOpen rfl (by decide) (by decide +kernel) (by decide)

end Etna.LandingSegmentRegression
