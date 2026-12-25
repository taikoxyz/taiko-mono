import EtnaProofs.Land

namespace Etna.LandRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment Etna.Design.L2StakingProtocol Etna.Design.Land

set_option maxRecDepth 20000

/-- The fallback key; the Inbox's fallback key hash 10 opens to it. -/
private def keyA : Hash := compressedKey 2 17

private def committee : Rules := ⟨fun _ ↦ true, fun keys ↦ if keys = [keyA] then 10 else 12⟩

private def inbox0 : Inbox := { owner := 20, settings := ⟨[keyA], 10, 1⟩, timing := ⟨1152⟩ }

private def leafOf (height : Nat) (elHash cometHash : Hash) : Hash :=
  height + 1000 * elHash + 1000000 * cometHash

private def cutOf (leaves : List Hash) : Hash := 7 * leaves.sum

/-- Adapters whose verifier accepts proof [1] for the statements `accept` lists. -/
private def landRules (accept : Statement → Bool) : LandRules :=
  ⟨leafOf, cutOf, List.sum, fun st ↦ if accept st then 1 else 0,
    fun hash proof ↦ hash == 1 && proof == [1], 8⟩

private def anyStatement : LandRules := landRules fun _ ↦ true

private def env : L1Env := ⟨1000, fun n ↦ if n < 1000 then 5000 + n else 0, [7], true⟩

/-- Block x has EL hash 600 + x and Comet hash 700 + x. -/
private def landInput (p h : Nat) : LandInput := ⟨p, h, 600 + h, 700 + h, 400 + h, 20⟩

private def leaf (x : Nat) : Hash := leafOf x (600 + x) (700 + x)

private def started : Option Inbox := start inbox0 100 20 200 900

-- The landing of (100, 104] overlaps (100, 102] from the same origin p = 100.
private def afterA : Option Inbox := do
  let inbox ← started
  land anyStatement env inbox (landInput 100 102) [leaf 101] [1]

-- The verifier and all preceding checks pass, but SignalService rejects the zero root.
example : (started.bind fun inbox ↦
    land anyStatement env inbox { landInput 100 102 with lastStateRoot := 0 }
      [leaf 101] [1]) = none := by decide

-- The committed state keeps the old checkpoint, landing records and signals.
example : ∀ inbox ∈ afterA,
    (land anyStatement { env with signalServiceWriteOK := false } inbox (landInput 100 104)
      [leaf 101, leaf 102, leaf 103] [1]).getD inbox = inbox := by
  intro inbox _
  exact land_checkpoint_write_reverts (Or.inr rfl)

private def afterB : Option Inbox := do
  let inbox ← afterA
  land anyStatement env inbox (landInput 100 104) [leaf 101, leaf 102, leaf 103] [1]

private def landFrom (state : Option Inbox) (input : LandInput) (leaves : List Hash)
    (proof : List UInt8 := [1]) : Option Nat :=
  (state.bind fun inbox ↦ land anyStatement env inbox input leaves proof).map (·.checkpoint)

-- The second landing's record names actual parent 102 even though the proof starts at 100.
example : started.map (·.checkpoint) = some 100 ∧ started.map (·.checkpointHash) = some 900 ∧
    started.map (·.landings) = some [⟨100, 900, 0, 0, 100⟩] ∧
    afterB.map (fun inbox ↦ (inbox.checkpoint, inbox.checkpointHash)) =
      some ((104, 704) : Nat × Nat) ∧
    afterB.map (·.landingAt 104) = some (some ⟨104, 704, 804, 0, 102⟩) ∧
    afterB.map (·.signals) = some [⟨104, 704, 504⟩, ⟨102, 702, 502⟩] := by
  decide

-- Each field of the leaf at c must match, even if the verifier accepts every statement.
example : landFrom afterA (landInput 100 104) [leaf 101, leafOf 103 702 802, leaf 103] = none ∧
    landFrom afterA (landInput 100 104) [leaf 101, leafOf 102 703 802, leaf 103] = none ∧
    landFrom afterA (landInput 100 104) [leaf 101, leafOf 102 702 803, leaf 103] = none ∧
    landFrom afterA (landInput 100 104) [leaf 101, leaf 102, leaf 103] = some 104 := by decide

-- Reject a settled target, missing or extra interior leaves, and an invalid proof.
example : landFrom afterA (landInput 100 102) [leaf 101] = none ∧
    landFrom afterA (landInput 100 104) [leaf 101, leaf 102] = none ∧
    landFrom afterA (landInput 102 103) [leaf 103] = none ∧
    landFrom afterA (landInput 102 103) [] [0] = none ∧
    landFrom afterA (landInput 102 103) [] = some 103 := by decide

-- p > c: a state whose c was put back to 102 while 104's record remains.
private def rewound : Option Inbox :=
  afterB.map ({ · with checkpoint := 102, checkpointHash := 702 })
example : landFrom rewound (landInput 104 105) [] = none ∧
    landFrom rewound (landInput 102 105) [leaf 103, leaf 104] = some 105 := by decide

-- After recovery the retained record at 104 is usable. The earlier one at 102 is not.
private def recovered : Option Inbox := do
  let inbox ← afterB
  recoverWithFallback inbox 20 30 300 ⟨104, 0, 400, 0⟩

-- A synthetic state exercises the removal of the redundant generation comparison.
private def staleAbove : Option Inbox :=
  recovered.map fun inbox ↦
    { inbox with checkpoint := 106, checkpointHash := 706,
                 landings := ⟨106, 706, 806, 0, 104⟩ :: inbox.landings }

example : recovered.map (·.generation) = some (some 1) ∧
    recovered.map (·.generationStartHeight) = some (some 104) ∧
    recovered.map (·.settings.minTotalStake) = some forceFallback ∧
    recovered.map (·.landingAt 104) = some (some ⟨104, 704, 804, 0, 102⟩) ∧
    landFrom recovered (landInput 104 105) [] = some 105 ∧
    landFrom recovered (landInput 102 105) [leaf 103, leaf 104] = none ∧
    landFrom staleAbove (landInput 106 107) [] = some 107 := by decide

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

private def recoveryOrigin : GenerationOrigin := ⟨104, 30, 300, 10, ⟨1152⟩⟩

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
    landFrom recovered (landInput 104 107) [leaf 105, leaf 106] = some 107 := by
  decide +kernel

private def keyB : Hash := compressedKey 2 18

-- The sentinel does not fix the keys. The anchor at 106 is the first to carry a
-- `setFallbackKeys [keyB]` that leaves the threshold alone, so keyB signs 108 (COMM-4.3-19).
example :
    let inputAt := fun height ↦ some (if height < 106
      then ⟨captured height, ⟨forceFallback, 10⟩, [keyA]⟩
      else ⟨captured height, ⟨forceFallback, 12⟩, [keyB]⟩)
    [105, 106, 107, 108].map (signingSet committee recoveryOrigin [keyA] inputAt) =
      [some fallbackSet, some fallbackSet, some fallbackSet, some [⟨keyB, 1⟩]] := by
  decide +kernel

-- Each premise of recovery_lands_again holds on one fixture, which then lands (100, 101].

private def startedAt100 : Inbox :=
  { inbox0 with generation := some 0, checkpoint := 100, checkpointHash := 900,
                origins := [(0, ⟨100, 20, 200, 10, ⟨1152⟩⟩)],
                landings := [⟨100, 900, 0, 0, 100⟩] }

private def recoveredAt100 : Inbox :=
  { startedAt100 with settings := ⟨[keyA], 10, forceFallback⟩, generation := some 1,
                      recoveryNonce := 1,
                      origins := (1, ⟨100, 30, 300, 10, ⟨1152⟩⟩) :: startedAt100.origins }

private def block101 : SegmentBlock :=
  ⟨801, 701, ⟨101, none, setHash fallbackSet, setHash fallbackSet⟩,
    ⟨captured 101, ⟨1, 10⟩, [keyA]⟩, some (commitBy keyA 101)⟩

private def next101 : NextBlock := ⟨block101, 501, 20⟩

private def certifiedStatement : Statement :=
  ⟨1, ⟨100, 900, 0⟩, ⟨101, 701, 801⟩, 501, 5020, 7, cutOf []⟩

private def strictRules : LandRules := landRules (· == certifiedStatement)

-- Only the reference header hash reaches the statement. The parent contributes its two hashes.
example : statement strictRules env 1 (next101.input 100) ⟨100, 900, 0, 0, 100⟩ [] =
      certifiedStatement ∧
    statement strictRules { env with blockHash := fun _ ↦ 5020 } 1
      { next101.input 100 with l1ReferenceBlockNumber := 22 } ⟨100, 900, 0, 4, 80⟩ [] =
      certifiedStatement ∧
    statement strictRules env 1 { next101.input 100 with l1ReferenceBlockNumber := 22 }
      ⟨100, 900, 0, 0, 100⟩ [] ≠ certifiedStatement := by decide

private def guest : GuestRules :=
  ⟨boundaryFor [block101], verifyVote, fun _ ↦ "etna",
    fun hash generation ↦ if hash = 5020 ∧ generation = 1 then
      some ⟨100, 30, 300, 10, ⟨1152⟩⟩ else none⟩

private def valid : ExecutionValid := fun st _ ↦ st = certifiedStatement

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
  intro st _ _ ⟨_, _, _, _, _, _, isValid⟩
  rw [isValid]
  exact ⟨[1], by decide⟩

private theorem sound : VerifierSound strictRules guest valid := by
  intro st proof accepted
  rw [only_certified accepted]
  exact ⟨⟨100, 30, 300, 10, ⟨1152⟩⟩, by decide, [keyA], next101.segment ⟨100, 900, 0, 0, 100⟩,
    by decide +kernel, rfl, by decide, rfl, rfl⟩

private theorem reachable : Reachable strictRules 100 900 startedAt100 :=
  .start (owner := 20) (settings := ⟨[keyA], 10, 1⟩) (timing := ⟨1152⟩)
    (schedule := {}) (nonce := 0) (l1Block := 20) (timestamp := 200) (by decide)

private theorem recovery : Recovery committee startedAt100 30 300 ⟨100, 0, 400, 0⟩ recoveredAt100 :=
  .withFallback (by decide)

private theorem signs : FallbackSigns guest recoveredAt100 1 [keyA] next101.block :=
  ⟨⟨100, 30, 300, 10, ⟨1152⟩⟩, fallbackSet, commitBy keyA 101, by decide, by decide,
    by decide, rfl, rfl, by decide +kernel⟩

private theorem executes : ExecutionLive strictRules valid env recoveredAt100 1 next101 :=
  ⟨⟨100, 900, 0, 0, 100⟩, by decide, rfl, by decide⟩

private theorem live : L1Live guest env recoveredAt100 1 next101.reference := by
  unfold L1Live
  decide

example : ∃ proof landed,
    land strictRules env recoveredAt100 (next101.input 100) [] proof = some landed ∧
      landed.checkpoint = 101 ∧ landed.generation = some 1 :=
  recovery_lands_again (guest := guest) hashes complete reachable recovery rfl signs executes live
    (by decide) (by decide)

-- The verifier fixture is sound too, and land accepts the certified statement's proof.
example : VerifierSound strictRules guest valid ∧
    (land strictRules env recoveredAt100 (next101.input 100) [] [1]).map (·.checkpoint) =
      some 101 :=
  ⟨sound, by decide⟩

end Etna.LandRegression
