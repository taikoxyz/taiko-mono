import EtnaProofs.Funds

namespace Etna.FundsRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment Etna.Design.L2StakingProtocol Etna.Design.Land Etna.Design.Funds
  Etna.Design.SignalService

set_option maxRecDepth 20000

/-! One fixture on which every premise holds. The Etna start is S = 100 with the start's hash
900. Generation 0 lands (100, 101] and then (100, 102] from the same origin; or the DAO
recovers at c = 101 and generation 1 lands (101, 102]. The verifier accepts exactly those three
statements, and each is certified: the fallback key signs every block. -/

/-- The fallback key; the Inbox's fallback key hash 10 opens to it. -/
private def keyA : Hash := compressedKey 2 17

private def committee : Rules := ⟨fun _ ↦ true, fun keys ↦ if keys = [keyA] then 10 else 12⟩

private def fallbackSet : List Member := [⟨keyA, 1⟩]

private def setHash (members : List Member) : Hash :=
  (members.map Member.key).sum + 3 * (members.map Member.power).sum

private def verifyVote : VerifyVote := fun _ vote ↦ vote.signature == [38]

/-- The fallback key's commit of the block with Comet hash `hash` at `height`. -/
private def commitOn (hash height : Nat) : Commit :=
  ⟨height, 0, ⟨hash, 1, 900⟩, [⟨keyA, 2, height, 0, some ⟨hash, 1, 900⟩, 92, [38]⟩]⟩

/-- A block the fallback key signs and commits. Its post-state anchor proves the sentinel, so
the fallback key also signs two blocks later. -/
private def block (height elHash cometHash : Nat) (parent : Option Hash) : SegmentBlock :=
  ⟨cometHash, elHash, ⟨height, parent, setHash fallbackSet, setHash fallbackSet⟩,
    ⟨⟨0, 0, []⟩, ⟨forceFallback, 10⟩, [keyA]⟩, some (commitOn cometHash height)⟩

/-- Generation 0's blocks 101 and 102, and generation 1's first block 102. -/
private def b101 : SegmentBlock := block 101 701 801 none
private def b102 : SegmentBlock := block 102 702 802 (some 801)
private def r102 : SegmentBlock := block 102 712 812 none

private def origin0 : GenerationOrigin := ⟨100, 20, 200, 10, ⟨1152⟩⟩
private def origin1 : GenerationOrigin := ⟨101, 30, 300, 10, ⟨1152⟩⟩

private def guest : GuestRules :=
  ⟨⟨committee, fun hash ↦ ([b101, b102, r102].find? (·.cometHash == hash)).map (·.header),
      fun _ _ ↦ none, setHash⟩,
    verifyVote, fun _ ↦ "etna",
    fun hash generation ↦ if hash = 5020 then [origin0, origin1][generation]? else none⟩

private def leafOf (height : Nat) (elHash cometHash : Hash) : Hash :=
  if height = 101 ∧ elHash = 701 ∧ cometHash = 801 then 1 else 0

private def cutOf (leaves : List Hash) : Hash :=
  if leaves = [1] then 1 else 0

private def env : L1Env := ⟨1000, fun n ↦ if n < 1000 then 5000 + n else 0, [7], true⟩

private def startRec : Checkpoint := startRecord 100 900
private def recordA : Checkpoint := ⟨101, 701, 801, 0, 100⟩
private def leaf101 : Hash := leafOf 101 701 801

/-- Block x of generation 0 has state root 400 + x; generation 1's block 102 has 512. -/
private def inputA : LandInput := ⟨100, 101, 701, 801, 501, 20⟩
private def inputB : LandInput := ⟨100, 102, 702, 802, 502, 20⟩
private def inputC : LandInput := ⟨101, 102, 712, 812, 512, 20⟩

private def stA : Statement := ⟨0, ⟨100, 900, 0⟩, ⟨101, 701, 801⟩, 501, 5020, 7, cutOf []⟩
private def stB : Statement :=
  ⟨0, ⟨100, 900, 0⟩, ⟨102, 702, 802⟩, 502, 5020, 7, cutOf [leaf101]⟩
private def stC : Statement := ⟨1, ⟨101, 701, 801⟩, ⟨102, 712, 812⟩, 512, 5020, 7, cutOf []⟩

private def certified : List Statement := [stA, stB, stC]

/-- The verifier accepts proof [1] for exactly the three certified statements. -/
private def rules : LandRules :=
  ⟨leafOf, cutOf, List.sum, fun st ↦ if st ∈ certified then 1 else 0,
    fun hash proof ↦ hash == 1 && proof == [1], 8⟩

private def valid : ExecutionValid := fun st segment ↦
  (st = stA ∧ segment.blocks = [b101]) ∨
  (st = stB ∧ segment.blocks = [b101, b102]) ∨
  (st = stC ∧ segment.blocks = [r102])

private theorem widths : GuestCutWidths rules valid := by
  constructor
  · intro height elHash cometHash
    change leafOf height elHash cometHash < limit256
    unfold leafOf
    split <;> decide
  · intro st segment executed
    rcases executed with ⟨_, blocks⟩ | ⟨_, blocks⟩ | ⟨_, blocks⟩ <;>
      rw [blocks] <;>
      decide

private theorem only_certified {st : Statement} {proof : List UInt8}
    (accepted : rules.verifyProof (rules.statementHash st) proof = true) : st ∈ certified := by
  by_cases listed : st ∈ certified
  · exact listed
  · simp [rules, listed] at accepted

private theorem sound : VerifierSound rules guest valid := by
  intro st proof accepted
  rcases List.mem_cons.mp (only_certified accepted) with rfl | listed
  · exact ⟨origin0, by decide, [keyA], ⟨⟨100, 900, 0⟩, ⟨[], []⟩, [b101]⟩,
      by decide +kernel, rfl, by decide, rfl, by unfold valid; decide⟩
  rcases List.mem_cons.mp listed with rfl | listed
  · exact ⟨origin0, by decide, [keyA], ⟨⟨100, 900, 0⟩, ⟨[], []⟩, [b101, b102]⟩,
      by decide +kernel, rfl, by decide, rfl, by unfold valid; decide⟩
  rcases List.mem_cons.mp listed with rfl | listed
  · exact ⟨origin1, by decide, [keyA], ⟨⟨101, 701, 801⟩, ⟨[], []⟩, [r102]⟩,
      by decide +kernel, rfl, by decide, rfl, by unfold valid; decide⟩
  exact absurd listed List.not_mem_nil

/-! The runs. Each state is the call's result. -/

private def inbox0 : Inbox := { owner := 20, settings := ⟨[keyA], 10, 1⟩, timing := ⟨1152⟩ }
private def started : Inbox := (start inbox0 100 20 200 900).getD inbox0
private def laterEnv : L1Env := { env with blockNumber := 1001 }
private def landedA : Inbox := (land rules env started inputA [] [1]).getD started
private def landedB : Inbox := (land rules laterEnv landedA inputB [leaf101] [1]).getD landedA
private def sentinelSet : Inbox := { landedA with settings := ⟨[keyA], 10, forceFallback⟩ }
private def recovered : Inbox :=
  (recover sentinelSet 20 30 300 ⟨101, 0, 400, 0⟩).getD sentinelSet
private def landedC : Inbox := (land rules env recovered inputC [] [1]).getD recovered

private theorem reachedStart : Reachable rules 100 900 started :=
  .start (owner := 20) (settings := ⟨[keyA], 10, 1⟩) (timing := ⟨1152⟩)
    (schedule := {}) (nonce := 0) (l1Block := 20) (timestamp := 200) (by decide)

private theorem reachedA : Reachable rules 100 900 landedA :=
  .step reachedStart (.landed (env := env) (input := inputA) (leaves := []) (proof := [1])
    (by decide))

private theorem reachedB : Reachable rules 100 900 landedB :=
  .step reachedA (.landed (env := laterEnv) (input := inputB) (leaves := [leaf101]) (proof := [1])
    (by decide))

private theorem reachedSentinel : Reachable rules 100 900 sentinelSet :=
  .step reachedA (.setMinTotalStake (settings := ⟨[keyA], 10, forceFallback⟩) (caller := 20)
    (value := forceFallback) (by decide))

private theorem reachedRecovered : Reachable rules 100 900 recovered :=
  .step reachedSentinel (.recover (caller := 20) (l1Block := 30) (timestamp := 300)
    (authorization := ⟨101, 0, 400, 0⟩) (by decide))

private theorem reachedC : Reachable rules 100 900 landedC :=
  .step reachedRecovered (.landed (env := env) (input := inputC) (leaves := []) (proof := [1])
    (by decide))

example : recordA.generation = 0 ∨ 101 = 100 :=
  reachable_parent_generation reachedB (by decide) (by decide) (by decide) (by decide)

example : started.generation = landedB.generation := by
  have steps : Steps rules started landedB :=
    .step (.step .refl (.landed (next := landedA) (env := env) (input := inputA)
      (leaves := []) (proof := [1]) (by decide)))
      (.landed (env := laterEnv) (input := inputB) (leaves := [leaf101]) (proof := [1]) (by decide))
  exact (same_nonce_same_generation steps).2 (by decide)

-- Two landings from p = 100: the second names actual parent c = 101. Both saved checkpoints
-- are certified, each at the end of a chain from the start record.
example : landedB.landings = [⟨102, 702, 802, 0, 101⟩, recordA, startRec] ∧
    landedB.signals = [⟨102, 702, 502⟩, ⟨101, 701, 501⟩] := by decide

example : ∀ signal ∈ landedB.signals, CertifiedCheckpoint rules guest valid startRec signal :=
  (reachable_checkpoints_certified sound reachedB).2

-- A recovery between landings: generation 1 starts at c = 101 and its first landing's proof
-- origin is generation 0's record there, so its chain runs through landing (100, 101] to the
-- start record.
example : recovered.generationStartHeight = some 101 ∧ recovered.checkpoint = 101 ∧
    landedC.landings = [⟨102, 712, 812, 1, 101⟩, recordA, startRec] ∧
    landedC.signals = [⟨102, 712, 512⟩, ⟨101, 701, 501⟩] := by decide

example : CertifiedChain rules guest valid startRec ⟨102, 712, 812, 1, 101⟩ :=
  .landed (st := stC) (record := recordA)
    (.landed (st := stA) .root rfl (sound stA [1] (by decide))) rfl (sound stC [1] (by decide))

example : ∀ record ∈ landedC.landings, CertifiedChain rules guest valid startRec record :=
  (reachable_checkpoints_certified sound reachedC).1

/-! The L1 Bridge after the two landings. The SignalService is L1's: `usesBeaconRoots` false,
so the nonzero EIP-4788 root 77 it could read for block id 103 never answers. -/

private def l1 : L2Config := ⟨11, false⟩
private def beacon : Nat → Option Hash := fun _ ↦ some 77
private def adapters : Bridge.Adapters := ⟨fun root slot proof ↦ slot < 10 && proof == root, id⟩
private def fresh : Bridge.Contracts := ⟨fun _ ↦ .new⟩

/-- Two Unzen checkpoints the Inbox forwarded before the start write, the later at S = 100. -/
private def unzen : List Saved := [⟨100, 500⟩, ⟨99, 499⟩]
private def resolveB : Nat → Option Hash := stateRoot l1 beacon (checkpointStore unzen landedB)

private theorem matchesCut : MatchesLandingCut rules landedA inputB [leaf101] recordA := by
  unfold MatchesLandingCut
  decide

private theorem bindsCut : LandingCutBinding rules landedA.checkpoint [leaf101] recordA := by
  constructor
  · intro other _ sameHash
    by_cases equal : other = [1]
    · simp [leaf101, leafOf, equal]
    · change cutOf [1] = cutOf other at sameHash
      simp [cutOf, equal] at sameHash
  · intro elHash cometHash _ _ sameHash
    change leafOf 101 701 801 = leafOf 101 elHash cometHash at sameHash
    simpa [leafOf, recordA] using sameHash

-- The exact same input, leaf vector and proof can land from p before the competitor or above
-- c after it. The second case keeps the checkpoint saved by the competing landing.
private def prepared : Inbox := (land rules env started inputB [leaf101] [1]).getD started

private theorem replayed : land rules laterEnv landedA inputB [leaf101] [1] = some landedB := by
  obtain ⟨next, result⟩ := land_reuses_proof_at_cut (base := started) (preparedEnv := env)
    (env := laterEnv) (proof := [1])
    (prepared := prepared) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
    (by decide) rfl matchesCut
  simp only [landedB, result, Option.getD_some]

private theorem stitched :
    landedB.checkpoint = 102 ∧ landedB.landingAt 101 = some recordA ∧ resolveB 102 = some 502 ∧
      Run rules l1 beacon unzen 100 900 landedB [] := by
  have result := overlap_settles_suffix
    (config := l1) (beacon := beacon) (atStart := unzen) (tip := recordA) (generation := 0)
    (next := landedB)
    (input := inputB) (leaves := [leaf101]) (proof := [1]) sound
    (Run.inboxCall (Run.start reachedStart) (.landed (env := env) (input := inputA)
      (leaves := []) (proof := [1]) (by decide))) widths (by decide) (by decide) (by decide) bindsCut replayed
  obtain ⟨_, _, _, _, -, -, -, -, -, -, height, -, keeps, -, root, run⟩ := result
  exact ⟨height, (keeps 101 (by decide)).trans (by decide), root, run⟩

/-- Message 7 is proven against checkpoint 102's state root 502; message 8 against the root 77
at block id 103, where the store holds no checkpoint; message 9 against the Unzen checkpoint at
S. -/
private def calls : List ((Nat → Option Hash) × Bridge.Call) :=
  [(resolveB, .processMessage 7 (some ⟨102, 502, 502⟩) true),
    (resolveB, .processMessage 8 (some ⟨103, 77, 77⟩) true),
    (resolveB, .processMessage 9 (some ⟨100, 500, 500⟩) true)]

private theorem joint : Run rules l1 beacon unzen 100 900 landedB calls :=
  .bridgeCall (.processMessage 9 (some ⟨100, 500, 500⟩) true)
    (.bridgeCall (.processMessage 8 (some ⟨103, 77, 77⟩) true)
      (.bridgeCall (.processMessage 7 (some ⟨102, 502, 502⟩) true) stitched.2.2.2))

-- Messages 7 and 9 are processed. Message 8 reverts and stays NEW: its root is no saved
-- checkpoint, and only an L2 configuration would read the EIP-4788 root.
example : [7, 8, 9].map (Bridge.run adapters fresh calls).status = [.done, .new, .done] ∧
    resolveB 102 = some 502 ∧ resolveB 103 = none ∧ resolveB 100 = some 500 ∧
    stateRoot ⟨11, true⟩ beacon (checkpointStore unzen landedB) 103 = some 77 := by decide

-- The premises hold for both processed messages.
example : ∀ message ∈ [7, 9], ∃ before resolveRoot hop invoked after,
    calls = before ++ (resolveRoot, Bridge.Call.processMessage message (some hop) invoked) ::
      after ∧
      ((∃ root, ⟨hop.blockId, root⟩ ∈ unzen ∧
          adapters.verifyMerkle root (adapters.signalSlot message) hop.merkleProof = true) ∨
        ∃ signal, landedB.signalAt hop.blockId = some signal ∧
          adapters.verifyMerkle signal.stateRoot (adapters.signalSlot message)
            hop.merkleProof = true ∧
          CertifiedCheckpoint rules guest valid startRec signal) := fun message listed ↦
  consumed_message_proven_against_saved_checkpoint (s := fresh) sound rfl joint rfl
    (Or.inr ((by decide : ∀ message ∈ [7, 9],
      (Bridge.run adapters fresh calls).status message = .done) message listed))

-- The first alternative is needed: no landing saved the checkpoint that message 9 used.
example : landedB.signalAt 100 = none := by decide

end Etna.FundsRegression
