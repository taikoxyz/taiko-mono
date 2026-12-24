import EtnaProofs.Settlement

namespace Etna.SettlementRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment Etna.Design.L2StakingProtocol Etna.Design.Land Etna.Design.Funds
  Etna.Design.Settlement

set_option maxRecDepth 20000

/-! One history on which every premise of `landed_checkpoints_signed` holds. The Etna start is
S = 100. Generation 0 lands (100, 101], (101, 103], (103, 104] and, over the last one, (103, 105].
The DAO recovers at c = 105 and generation 1 lands (105, 106]. The verifier accepts exactly those
five statements. One key `a` exists. It signs with power 1 as the fallback set and with power 3 as
the candidate, which signs 103 and 104. -/

private def a : Hash := compressedKey 2 17

private def committee : Rules :=
  ⟨fun key ↦ key == a, fun keys ↦ if keys = [a] then 10 else limit256⟩

private def fallbackSet : List Member := [⟨a, 1⟩]
private def candidate : List Member := [⟨a, 3⟩]

/-- Every valid set is `a` with some power, which the sum binds. -/
private def setHash (members : List Member) : Hash := (members.map Member.power).sum

private def chainId (generation : Nat) : String := if generation = 0 then "etna-0" else "etna-1"

private def verifyVote : VerifyVote := fun domain vote ↦
  vote.signature == (if domain == "etna-0" then [38] else [39])

private def commitOn (hash height : Nat) (signature : UInt8) : Commit :=
  ⟨height, 0, ⟨hash, 1, 900⟩, [⟨a, 2, height, 0, some ⟨hash, 1, 900⟩, 92, [signature]⟩]⟩

/-- A post-state from which the candidate signs two blocks later. -/
private def fresh (height : Nat) : DecisionInput :=
  ⟨⟨height, 120, packSnapshotSeat 2 17 3 :: List.replicate 127 default⟩, ⟨120, 10⟩, [a]⟩
/-- A post-state from which the fallback set signs two blocks later. -/
private def sentinel : DecisionInput := ⟨⟨0, 0, []⟩, ⟨forceFallback, 10⟩, [a]⟩

/-- Block x of generation 0 has EL hash 600 + x and Comet hash 700 + x. -/
private def block (height : Nat) (parent : Option Hash) (current next : List Member)
    (input : DecisionInput) : SegmentBlock :=
  ⟨700 + height, 600 + height, ⟨height, parent, setHash current, setHash next⟩, input,
    some (commitOn (700 + height) height 38)⟩

private def b101 : SegmentBlock := block 101 none fallbackSet fallbackSet (fresh 101)
private def b102 : SegmentBlock := block 102 (some 801) fallbackSet candidate (fresh 102)
private def b103 : SegmentBlock := block 103 (some 802) candidate candidate sentinel
private def b104 : SegmentBlock := block 104 (some 803) candidate fallbackSet sentinel
private def b105 : SegmentBlock := block 105 (some 804) fallbackSet fallbackSet sentinel
/-- Generation 1's first block. -/
private def r106 : SegmentBlock :=
  ⟨816, 716, ⟨106, none, setHash fallbackSet, setHash fallbackSet⟩, sentinel,
    some (commitOn 816 106 39)⟩

private def known : List SegmentBlock := [b101, b102, b103, b104, b105, r106]

private def origin0 : GenerationOrigin := ⟨100, 20, 200, 10, ⟨1152⟩⟩
private def origin1 : GenerationOrigin := ⟨105, 30, 300, 10, ⟨1152⟩⟩

/-- L1 block 20, with hash 5020, holds generation 0's origin; block 40 holds both. -/
private def guest : GuestRules :=
  ⟨⟨committee, fun hash ↦ (known.find? (·.cometHash == hash)).map (·.header),
      fun height hash ↦
        (known.find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map (·.input),
      setHash⟩,
    verifyVote, chainId,
    fun hash generation ↦
      if hash = 5020 then [origin0][generation]?
      else if hash = 5040 then [origin0, origin1][generation]? else none⟩

private def leafOf (height : Nat) (elHash cometHash : Hash) : Hash :=
  height + 1000 * elHash + 1000000 * cometHash

private def env : L1Env := ⟨1000, fun n ↦ if n < 1000 then 5000 + n else 0, [7], true⟩

/-- Block x has state root 400 + x. -/
private def inputTo (parent last elHash cometHash reference : Nat) : LandInput :=
  ⟨parent, last, elHash, cometHash, 400 + last, reference⟩

private def noOpenings : ValidatorOpenings := ⟨[], []⟩
private def at101 : ProofCheckpoint := ⟨101, 701, 801⟩
private def at103 : ProofCheckpoint := ⟨103, 703, 803⟩
private def at105 : ProofCheckpoint := ⟨105, 705, 805⟩

/-- The landings the verifier accepts, each with the segment its guest opened. -/
private def landings : List (Statement × Segment) := [
  (⟨0, ⟨100, 900, 0⟩, at101, 501, 5020, 7, 0⟩, ⟨⟨100, 900, 0⟩, noOpenings, [b101]⟩),
  (⟨0, at101, at103, 503, 5020, 7, leafOf 102 702 802⟩,
    ⟨at101, ⟨fallbackSet, []⟩, [b102, b103]⟩),
  (⟨0, at103, ⟨104, 704, 804⟩, 504, 5020, 7, 0⟩, ⟨at103, ⟨candidate, candidate⟩, [b104]⟩),
  (⟨0, at103, at105, 505, 5020, 7, leafOf 104 704 804⟩,
    ⟨at103, ⟨candidate, candidate⟩, [b104, b105]⟩),
  (⟨1, at105, ⟨106, 716, 816⟩, 506, 5040, 7, 0⟩, ⟨at105, noOpenings, [r106]⟩)]

private def rules : LandRules :=
  ⟨leafOf, List.sum, List.sum, fun st ↦ if st ∈ landings.map Prod.fst then 1 else 0,
    fun hash proof ↦ hash == 1 && proof == [1], 8⟩

private def valid : ExecutionValid := fun st segment ↦ (st, segment) ∈ landings

/-! The premises. -/

private theorem setHash_binds : guest.boundary.SetHashBinds := by
  have single : ∀ members, validMembers committee members = true →
      ∃ power, members = [⟨a, power⟩] := by
    intro members isValid
    simp only [validMembers, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at isValid
    obtain ⟨⟨nonempty, -, distinct, -⟩, each⟩ := isValid
    have isA : ∀ member ∈ members, member.key = a := fun member listed ↦ by
      have := (each member listed).2
      simp only [validKey, committee, Bool.and_eq_true, beq_iff_eq] at this
      exact this.2
    match members, nonempty with
    | [⟨key, power⟩], _ => exact ⟨power, by rw [show key = a from isA _ List.mem_cons_self]⟩
    | first :: second :: rest, _ =>
      simp [isA first List.mem_cons_self,
        isA second (List.mem_cons_of_mem _ List.mem_cons_self)] at distinct
  intro members others isValid otherValid
  obtain ⟨power, rfl⟩ := single members isValid
  obtain ⟨other, rfl⟩ := single others otherValid
  simp [guest, setHash]

private theorem fallback_binds : FallbackHashBinds guest := by
  have only : ∀ expected keys members, fallback committee expected keys = some members →
      members = fallbackSet := by
    intro expected keys members opened
    unfold fallback at opened
    split at opened
    next checks =>
      obtain ⟨bounded, hashes, -⟩ := checks
      by_cases isA : keys = [a]
      · subst isA
        exact (Option.some.inj opened).symm
      · simp only [committee, isA, ite_false] at hashes
        exact absurd (hashes ▸ bounded) (Nat.lt_irrefl _)
    next => contradiction
  intro expected keys others members otherMembers opened otherOpened
  rw [only _ _ _ opened, only _ _ _ otherOpened]

private theorem opens : ExecutionOpensPostState guest valid := by
  have each : ∀ entry ∈ landings, ∀ last ∈ entry.2.blocks.getLast?,
      guest.boundary.openParentDecision last.header.height last.elHash = some last.input := by
    decide +kernel
  exact fun st segment executed ↦ each (st, segment) executed

private theorem sound : VerifierSound rules guest valid := by
  have each : ∀ entry ∈ landings, ∃ origin ∈ [origin0, origin1],
      guest.openOrigin entry.1.referenceHash entry.1.generation = some origin ∧
      acceptSegment guest.boundary guest.verifyVote (guest.chainId entry.1.generation) origin [a]
        entry.2 = true ∧
      entry.2.checkpoint = entry.1.parent ∧ terminalCheckpoint entry.2 = some entry.1.terminal ∧
      entry.1.cutHash = rules.cutHash (interiorLeaves rules entry.2) := by decide +kernel
  intro st proof accepted
  have listed : st ∈ landings.map Prod.fst := by
    by_cases listed : st ∈ landings.map Prod.fst
    · exact listed
    · simp [rules, listed] at accepted
  obtain ⟨entry, inLandings, rfl⟩ := List.mem_map.mp listed
  obtain ⟨origin, -, opened, accepts, parent, terminal, cut⟩ := each entry inLandings
  exact ⟨origin, opened, [a], entry.2, accepts, parent, terminal, cut, inLandings⟩

/-! The history. Each state is the call's result. -/

private def fresh0 : Inbox := { owner := 20, settings := ⟨[a], 10, 1⟩, timing := ⟨1152⟩ }
private def started : Inbox := (start fresh0 100 20 200 900).getD fresh0
private def landedA : Inbox :=
  (land rules env started (inputTo 100 101 701 801 20) [] [1]).getD started
private def landedB : Inbox :=
  (land rules env landedA (inputTo 101 103 703 803 20) [leafOf 102 702 802] [1]).getD landedA
private def landedC : Inbox :=
  (land rules env landedB (inputTo 103 104 704 804 20) [] [1]).getD landedB
private def landedD : Inbox :=
  (land rules env landedC (inputTo 103 105 705 805 20) [leafOf 104 704 804] [1]).getD landedC
private def recovered : Inbox := (recover landedD 20 30 300 ⟨105, 0, 400, 0⟩).getD landedD
private def landedE : Inbox :=
  (land rules env recovered (inputTo 105 106 716 816 40) [] [1]).getD recovered

/-- A reference block whose state holds origins that states of the history held. -/
private theorem reads {reference : Nat} {states : List Inbox}
    (held : ∀ generation ∈ [0, 1], ∀ origin ∈ guest.openOrigin (env.blockHash reference) generation,
      ∃ earlier ∈ states, earlier.originAt generation = some origin)
    (generation : Nat) (origin : GenerationOrigin)
    (opened : guest.openOrigin (env.blockHash reference) generation = some origin) :
    ∃ earlier ∈ states, earlier.originAt generation = some origin := by
  refine held generation ?_ origin opened
  match generation, opened with
  | 0, _ => exact List.mem_cons_self
  | 1, _ => exact List.mem_cons_of_mem _ List.mem_cons_self
  | generation + 2, opened =>
    simp only [guest] at opened
    split at opened
    · simp at opened
    · split at opened <;> simp at opened

private theorem history : History rules guest 100 900
    [landedE, recovered, landedD, landedC, landedB, landedA, started] := by
  refine .landed (env := env) (input := inputTo 105 106 716 816 40) (leaves := []) (proof := [1])
    (.called ?_ (.recover (caller := 20) (l1Block := 30) (timestamp := 300)
      (authorization := ⟨105, 0, 400, 0⟩) (by decide)) (by decide)) (by decide) (reads (by decide))
  refine .landed (env := env) (input := inputTo 103 105 705 805 20) (leaves := [leafOf 104 704 804])
    (proof := [1]) ?_ (by decide) (reads (by decide))
  refine .landed (env := env) (input := inputTo 103 104 704 804 20) (leaves := []) (proof := [1])
    ?_ (by decide) (reads (by decide))
  refine .landed (env := env) (input := inputTo 101 103 703 803 20) (leaves := [leafOf 102 702 802])
    (proof := [1]) ?_ (by decide) (reads (by decide))
  refine .landed (env := env) (input := inputTo 100 101 701 801 20) (leaves := []) (proof := [1])
    ?_ (by decide) (reads (by decide))
  exact .start (owner := 20) (settings := ⟨[a], 10, 1⟩) (timing := ⟨1152⟩) (schedule := {})
    (nonce := 0) (l1Block := 20) (timestamp := 200) (by decide)

example : landedE.landings =
    [⟨106, 716, 816, 1, 105⟩, ⟨105, 705, 805, 0, 104⟩, ⟨104, 704, 804, 0, 103⟩,
      ⟨103, 703, 803, 0, 101⟩, ⟨101, 701, 801, 0, 100⟩, startRecord 100 900] ∧
    landedE.signals = [⟨106, 716, 506⟩, ⟨105, 705, 505⟩, ⟨104, 704, 504⟩, ⟨103, 703, 503⟩,
      ⟨101, 701, 501⟩] := by decide

example : ∀ signal ∈ landedE.signals, ∃ record ∈ landedE.landings,
    Settled rules guest valid landedE record signal :=
  (landed_checkpoints_signed setHash_binds fallback_binds opens sound history).2

-- What `Settled` says of 105: three landings lead to it from S, past the one it overlaps, and the
-- fallback set, which block 103's post-state chose, signed it.
example : ∃ members commit, signingSet committee origin0 [a]
      (landedInput [b101, b102, b103, b104, b105]) 105 = some members ∧ members = fallbackSet ∧
    b105.commit = some commit ∧
    validCommit committee verifyVote "etna-0" 105 805 members commit = true :=
  ⟨fallbackSet, commitOn 805 105 38, by decide +kernel⟩

-- Under the other generation's chain_id the same commit counts for nothing.
example : validCommit committee verifyVote "etna-1" 105 805 fallbackSet (commitOn 805 105 38) =
    false := by decide +kernel

end Etna.SettlementRegression
