import EtnaProofs.Land

namespace Etna.LandRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment Etna.Design.L2StakingProtocol Etna.Design.Land

set_option maxRecDepth 20000

/-- The fallback key; the Inbox's fallback key hash 10 opens to it. -/
private def keyA : Hash := compressedKey 2 17

private def committee : Rules := ⟨fun _ ↦ true, fun keys ↦ if keys = [keyA] then 10 else 12⟩

private def inbox0 : Inbox := { owner := 20, settings := ⟨[keyA], 10, 1⟩, timing := ⟨60, 1152⟩ }

private def leafOf (height : Nat) (elHash cometHash : Hash) (head : Nat) : Hash :=
  height + 1000 * elHash + 1000000 * cometHash + 1000000000 * head

private def cutOf (generation p h : Nat) (leaves : List Hash) : Hash :=
  generation + 3 * p + 5 * h + 7 * leaves.sum

/-- Adapters whose verifier accepts proof [1] for the statements `accept` lists. -/
private def landRules (accept : Statement → Bool) : LandRules :=
  ⟨leafOf, cutOf, List.sum, fun st ↦ if accept st then 1 else 0,
    fun hash proof ↦ hash == 1 && proof == [1], 8⟩

private def anyStatement : LandRules := landRules fun _ ↦ true

private def env : L1Env := ⟨1000, fun n ↦ if n < 1000 then 5000 + n else 0, [7], true⟩

/-- Block x has EL hash 600 + x and Comet hash 700 + x. -/
private def landInput (p h head : Nat) : LandInput := ⟨p, h, 600 + h, 700 + h, 400 + h, 20, head⟩

private def leaf (x head : Nat) : Hash := leafOf x (600 + x) (700 + x) head

-- S = 100 with the start's hash 900; two forced inclusions are queued.
private def started : Option Inbox := do
  let inbox ← start inbox0 100 20 200 900
  let inbox ← saveForcedInclusion inbox
  saveForcedInclusion inbox

-- (100, 102] consumes one entry; (100, 104] then overlaps it from the same origin p = 100.
private def afterA : Option Inbox := do
  let inbox ← started
  land anyStatement env inbox (landInput 100 102 1) [leaf 101 0] [1]

-- The verifier and all preceding checks pass, but SignalService rejects the zero root.
example : (started.bind fun inbox ↦
    land anyStatement env inbox { landInput 100 102 1 with lastStateRoot := 0 }
      [leaf 101 0] [1]) = none := by decide

-- The committed state keeps the old checkpoint, FI head, landing records and signals.
example : ∀ inbox ∈ afterA,
    (land anyStatement { env with signalServiceWriteOK := false } inbox (landInput 100 104 2)
      [leaf 101 0, leaf 102 1, leaf 103 1] [1]).getD inbox = inbox := by
  intro inbox _
  exact land_checkpoint_write_reverts (Or.inr rfl)

private def afterB : Option Inbox := do
  let inbox ← afterA
  land anyStatement env inbox (landInput 100 104 2) [leaf 101 0, leaf 102 1, leaf 103 1] [1]

private def landFrom (state : Option Inbox) (input : LandInput) (leaves : List Hash)
    (proof : List UInt8 := [1]) : Option Nat :=
  (state.bind fun inbox ↦ land anyStatement env inbox input leaves proof).map (·.checkpoint)

-- Accepted: the start record is the first origin, the record at c = 102 carries the leaf at c
-- and the FI cursor, and the second landing's record names actual parent 102, not p = 100.
example : started.map (·.checkpoint) = some 100 ∧ started.map (·.checkpointHash) = some 900 ∧
    started.map (·.landings) = some [⟨100, 900, 0, 0, 0, 100⟩] ∧
    started.map (fun inbox ↦ (inbox.fiHead, inbox.fiTail)) = some ((0, 2) : Nat × Nat) ∧
    afterB.map (fun inbox ↦ (inbox.checkpoint, inbox.checkpointHash, inbox.fiHead)) =
      some ((104, 704, 2) : Nat × Nat × Nat) ∧
    afterB.map (·.landingAt 104) = some (some ⟨104, 704, 804, 2, 0, 102⟩) ∧
    afterB.map (·.signals) = some [⟨104, 704, 504⟩, ⟨102, 702, 502⟩] := by
  decide

-- Rejected: c ≥ h, a wrong leaf at c, a FI head past the tail or advancing more than h − c,
-- and a proof the verifier rejects. Each passes with that one input corrected.
example : landFrom afterA (landInput 100 102 1) [leaf 101 0] = none ∧
    landFrom afterA (landInput 100 104 2) [leaf 101 0, leaf 102 0, leaf 103 1] = none ∧
    landFrom afterA (landInput 100 104 2) [leaf 101 0, leaf 102 1, leaf 103 1] = some 104 ∧
    landFrom afterA (landInput 102 103 3) [] = none ∧
    landFrom (afterA.bind saveForcedInclusion) (landInput 102 103 3) [] = none ∧
    landFrom (afterA.bind saveForcedInclusion) (landInput 102 104 3) [leaf 103 2] = some 104 ∧
    landFrom afterA (landInput 102 103 2) [] [0] = none ∧
    landFrom afterA (landInput 102 103 2) [] = some 103 := by decide

-- p > c: a state whose c was put back to 102 while 104's record remains.
private def rewound : Option Inbox :=
  afterB.map ({ · with checkpoint := 102, checkpointHash := 702, fiHead := 1 })
example : landFrom rewound (landInput 104 105 2) [] = none ∧
    landFrom rewound (landInput 102 105 2) [leaf 103 1, leaf 104 2] = some 105 := by decide

-- Recovery at c = 104 starts generation 1 there. Origin p = 104 holds generation 0's record and
-- is accepted as the generation's start. A record of generation 0 at 106 > 104 is rejected as an
-- origin, and the same record written in generation 1 is accepted.
private def recovered : Option Inbox := do
  let inbox ← afterB
  recoverWithFallback inbox 20 30 300 ⟨0, 104, 0, 400⟩

private def staleAbove (generation : Nat) : Option Inbox :=
  recovered.map fun inbox ↦
    { inbox with checkpoint := 106, checkpointHash := 706,
                 landings := ⟨106, 706, 806, 2, generation, 104⟩ :: inbox.landings }

example : recovered.map (·.generation) = some (some 1) ∧
    recovered.map (·.generationStartHeight) = some (some 104) ∧
    recovered.map (·.settings.minTotalStake) = some forceFallback ∧
    recovered.map (·.landingAt 104) = some (some ⟨104, 704, 804, 2, 0, 102⟩) ∧
    landFrom recovered (landInput 104 105 2) [] = some 105 ∧
    landFrom (staleAbove 0) (landInput 106 107 2) [] = none ∧
    landFrom (staleAbove 1) (landInput 106 107 2) [] = some 107 := by decide

/-! A captured staking state: every one of the 128 seats is held by one owner. After
`recoverWithFallback`, the fallback key signs (104, 107], and the snapshot at 105 decides the
set of 107 only through the sentinel. -/

private def capturedSeats : List SnapshotSeat :=
  (List.range 128).map fun i ↦ packSnapshotSeat 3 (100 + i) 1

private def captured (height : Nat) : Snapshot := ⟨height, 10^24, capturedSeats⟩

private def fallbackSet : List Member := [⟨keyA, 1⟩]

private def setHash (members : List Member) : Hash :=
  (members.map Member.key).sum + 3 * (members.map Member.power).sum

private def verifyVote : VerifyVote := fun _ vote ↦ vote.signature == [38]

private def commitBy (key : Hash) (height : Nat) : Commit :=
  ⟨height, 0, ⟨700 + height, 1, 900⟩, [⟨key, 2, height, 0, some ⟨700 + height, 1, 900⟩, 92, [38]⟩]⟩

private def boundaryFor (known : List SegmentBlock) : BoundaryRules :=
  ⟨committee, fun hash ↦ (known.find? (·.cometHash == hash)).map (·.header),
    fun _ _ ↦ none, setHash⟩

/-- Block x of generation 1 with the given post-state anchor; only 107 carries a commit. -/
private def recoveryBlock (height : Nat) (anchor : Anchor) : SegmentBlock :=
  ⟨700 + height, 600 + height,
    ⟨height, if height = 105 then none else some (699 + height), setHash fallbackSet,
      setHash fallbackSet⟩,
    ⟨captured height, anchor, [keyA]⟩,
    if height = 107 then some (commitBy keyA 107) else none⟩

private def recoveryBlocks (anchor : Anchor) : List SegmentBlock :=
  [105, 106, 107].map (recoveryBlock · anchor)

private def recoveryOrigin : GenerationOrigin := ⟨104, 30, 300, 10, ⟨60, 1152⟩⟩

private def guestAccepts (anchor : Anchor) : Bool :=
  acceptSegment (boundaryFor (recoveryBlocks anchor)) verifyVote "etna" recoveryOrigin [keyA]
    ⟨⟨104, 704, 804⟩, ⟨[], []⟩, recoveryBlocks anchor⟩

-- Under the old threshold the captured seats are a usable candidate for 107; under the
-- sentinel the fallback key is. The fallback-signed landing passes the guest only then, and L1
-- lands it as generation 1's first landing.
example : (decision committee 105 (captured 105) ⟨1, 10⟩ [keyA]).map List.length = some 128 ∧
    decision committee 105 (captured 105) ⟨forceFallback, 10⟩ [keyA] = some fallbackSet ∧
    recovered.bind (·.originAt 1) = some recoveryOrigin ∧
    guestAccepts ⟨forceFallback, 10⟩ = true ∧ guestAccepts ⟨1, 10⟩ = false ∧
    landFrom recovered (landInput 104 107 2) [leaf 105 2, leaf 106 2] = some 107 := by
  decide +kernel

-- Each premise of recovery_lands_again holds on one fixture, which then lands (100, 101].

private def startedAt100 : Inbox :=
  { inbox0 with generation := some 0, checkpoint := 100, checkpointHash := 900,
                origins := [(0, ⟨100, 20, 200, 10, ⟨60, 1152⟩⟩)],
                landings := [⟨100, 900, 0, 0, 0, 100⟩] }

private def recoveredAt100 : Inbox :=
  { startedAt100 with settings := ⟨[keyA], 10, forceFallback⟩, generation := some 1,
                      recoveryNonce := 1,
                      origins := (1, ⟨100, 30, 300, 10, ⟨60, 1152⟩⟩) :: startedAt100.origins }

private def block101 : SegmentBlock :=
  ⟨801, 701, ⟨101, none, setHash fallbackSet, setHash fallbackSet⟩,
    ⟨captured 101, ⟨1, 10⟩, [keyA]⟩, some (commitBy keyA 101)⟩

private def next101 : NextBlock := ⟨block101, 501, 0, 20⟩

private def certifiedStatement : Statement :=
  ⟨1, next101.input 100, ⟨100, 900, 0, 0, 0, 100⟩, 5020, 7, cutOf 1 100 101 []⟩

private def strictRules : LandRules := landRules (· == certifiedStatement)

private def guest : GuestRules :=
  ⟨boundaryFor [block101], verifyVote, fun _ ↦ "etna",
    fun hash generation ↦ if hash = 5020 ∧ generation = 1 then
      some ⟨100, 30, 300, 10, ⟨60, 1152⟩⟩ else none⟩

private def valid : ExecutionValid := fun st _ _ ↦ st = certifiedStatement

private theorem only_certified {st : Statement} {proof : List UInt8}
    (accepted : strictRules.verifyProof (strictRules.statementHash st) proof = true) :
    st = certifiedStatement := by
  by_cases same : st = certifiedStatement
  · exact same
  · simp [strictRules, landRules, same] at accepted

private theorem hashes : LandedHashNonzero strictRules := fun _ _ accepted ↦ by
  rw [only_certified accepted]
  decide

private theorem complete : ProofComplete strictRules guest valid := by
  intro st _ _ ⟨_, _, _, _, _, _, _, _, _, isValid⟩
  rw [isValid]
  exact ⟨[1], by decide⟩

private theorem sound : VerifierSound strictRules guest valid := by
  intro st proof accepted
  rw [only_certified accepted]
  exact ⟨⟨100, 30, 300, 10, ⟨60, 1152⟩⟩, by decide, [keyA], next101.segment ⟨100, 900, 0, 0, 0, 100⟩,
    [0], by decide +kernel, rfl, by decide, rfl, rfl, rfl, rfl⟩

private theorem reachable : Reachable strictRules 100 900 startedAt100 :=
  .start (owner := 20) (settings := ⟨[keyA], 10, 1⟩) (timing := ⟨60, 1152⟩) (nonce := 0)
    (l1Block := 20) (timestamp := 200) (by decide)

private theorem recovery : Recovery committee startedAt100 30 300 ⟨0, 100, 0, 400⟩ recoveredAt100 :=
  .withFallback (by decide)

private theorem signs : FallbackSigns guest recoveredAt100 1 [keyA] next101.block :=
  ⟨⟨100, 30, 300, 10, ⟨60, 1152⟩⟩, fallbackSet, commitBy keyA 101, by decide, by decide,
    by decide, rfl, rfl, by decide +kernel⟩

private theorem executes : ExecutionLive strictRules valid env recoveredAt100 1 next101 :=
  ⟨⟨100, 900, 0, 0, 0, 100⟩, by decide, by decide, by decide, by decide, rfl, by decide⟩

private theorem live : L1Live guest env recoveredAt100 1 next101.reference := by
  unfold L1Live
  decide

example : ∃ proof landed,
    land strictRules env recoveredAt100 (next101.input 100) [] proof = some landed ∧
      landed.checkpoint = 101 ∧ landed.generation = some 1 :=
  recovery_lands_again (guest := guest) hashes complete reachable recovery signs executes live
    (by decide) (by decide)

-- The verifier fixture is sound too, and land accepts the certified statement's proof.
example : VerifierSound strictRules guest valid ∧
    (land strictRules env recoveredAt100 (next101.input 100) [] [1]).map (·.checkpoint) =
      some 101 :=
  ⟨sound, by decide⟩

end Etna.LandRegression
