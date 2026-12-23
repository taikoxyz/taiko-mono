import EtnaProofs.NodeRun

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

set_option exponentiation.threshold 320

private def encodeLeaves : List (Nat × Nat) → Nat
  | [] => 0
  | (key, power) :: rest => key + 2^258 * (power + 2^61 * encodeLeaves rest)

/-- Injective on leaves that fit it. Leaves of a valid set fit, and any other list gives 0. -/
private def digest (leaves : List (Nat × Nat)) : Nat :=
  if ∀ leaf ∈ leaves, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61 then 1 + encodeLeaves leaves else 0

private theorem encodeLeaves_injective : ∀ {leaves others : List (Nat × Nat)},
    (∀ leaf ∈ leaves, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61) →
    (∀ leaf ∈ others, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61) →
    encodeLeaves leaves = encodeLeaves others → leaves = others
  | [], [], _, _, _ => rfl
  | [], (_, _) :: _, _, bounds, same => by
    have := bounds _ List.mem_cons_self
    simp only [encodeLeaves] at same this
    omega
  | (_, _) :: _, [], bounds, _, same => by
    have := bounds _ List.mem_cons_self
    simp only [encodeLeaves] at same this
    omega
  | (key, power) :: rest, (other, otherPower) :: others, bounds, otherBounds, same => by
    have own := bounds _ List.mem_cons_self
    have others' := otherBounds _ List.mem_cons_self
    simp only [encodeLeaves] at same own others'
    have parts : key = other ∧ power = otherPower ∧ encodeLeaves rest = encodeLeaves others := by omega
    rw [parts.1, parts.2.1, encodeLeaves_injective
      (fun leaf listed ↦ bounds leaf (List.mem_cons_of_mem _ listed))
      (fun leaf listed ↦ otherBounds leaf (List.mem_cons_of_mem _ listed)) parts.2.2]

/-- `digest` is collision free on the leaves of valid sets, as `stock_hash_binds_sets` asks. -/
private theorem digest_collisionFree (leaves : List (Nat × Nat))
    (valid : ∀ leaf ∈ leaves, validKey committeeRules leaf.1 = true ∧
      0 < leaf.2 ∧ leaf.2 ≤ maxPower)
    (other : List (Nat × Nat)) (same : digest leaves = digest other) : leaves = other := by
  have fits : ∀ leaf ∈ leaves, leaf.1 < 2^258 ∧ 0 < leaf.2 ∧ leaf.2 < 2^61 := by
    intro leaf listed
    obtain ⟨key, positive, bounded⟩ := valid leaf listed
    simp only [validKey, limit256, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at key
    have keyPrefix : (leaf.1 : Nat) / 2^256 = 2 ∨ (leaf.1 : Nat) / 2^256 = 3 := key.1.1
    simp only [maxPower] at bounded
    omega
  unfold digest at same
  rw [ite_eq_left fits] at same
  split at same
  next bounded => exact encodeLeaves_injective fits bounded (Nat.add_left_cancel same)
  next => omega

/-- The stock validator-set hash, with `digest` in place of the Merkle root. -/
private def setHash (members : List Member) : Hash :=
  digest (NodeRun.stockLeaves id members)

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

private theorem setHash_binds (known : List SegmentBlock) : (rulesFor known).SetHashBinds :=
  fun _ _ valid _ ↦ NodeRun.stock_hash_binds_sets (rules := rulesFor known) (fun _ ↦ rfl)
    digest_collisionFree (fun _ _ _ _ ↦ id) _ _ valid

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
    (setHash_binds _) (terminalsOpen _ List.mem_cons_self) (by decide +kernel)
    (by decide +kernel) rfl
  joined

example : coveredByCommit (rulesFor bothLandings) verify chainId
    (signingSet committeeRules origin [a] (landedInput bothLandings)) bothLandings b41 :=
  landed_run_covered (start := firstLanding) (run := [secondLanding]) (setHash_binds _)
    terminalsOpen rfl (by decide) (by decide +kernel) (by decide)

end Etna.LandingSegmentRegression
