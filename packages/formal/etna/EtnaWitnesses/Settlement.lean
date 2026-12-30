import EtnaProofs.Settlement

namespace Etna.SettlementRegression
open Etna.Design Etna.Design.PerBlockCommittee Etna.Design.PerBlockGuest
  Etna.Design.LandingSegment Etna.Design.L2StakingProtocol Etna.Design.Land Etna.Design.Funds
  Etna.Design.Settlement Etna.Design.SignalService

set_option maxRecDepth 20000

/-! One history on which every premise of the settlement theorems holds. The Etna start is
S = 100. Generation 0 lands (100, 101], (101, 103], (103, 104] and, over the last one, (103, 105].
Then the verifier fails: it accepts a landing of 106 with a made-up hash and root, the DAO recovers
from it, and generation 1 lands 107 the same way. The rollback returns to 105, a recovery from there
starts generation 2, and it lands (105, 106]. One key `a` exists. It signs with power 1 as the
fallback set and with power 3 as the candidate, which signs 103 and 104. -/

private def a : Hash := compressedKey 2 17

private def committee : Rules :=
  ⟨fun key ↦ key == a, fun keys ↦ if keys = [a] then 10 else limit256⟩

private def fallbackSet : List Member := [⟨a, 1⟩]
private def candidate : List Member := [⟨a, 3⟩]

/-- Every valid set is `a` with some power, which the sum binds. -/
private def setHash (members : List Member) : Hash := (members.map Member.power).sum

private def chainId (generation : Nat) : String := if generation = 0 then "etna-0" else "etna-2"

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
/-- Generation 2's first block. -/
private def r106 : SegmentBlock :=
  ⟨816, 716, ⟨106, none, setHash fallbackSet, setHash fallbackSet⟩, sentinel,
    some (commitOn 816 106 39)⟩

private def known : List SegmentBlock := [b101, b102, b103, b104, b105, r106]

private def origin0 : GenerationOrigin := ⟨100, 20, 200, 10, ⟨1152⟩⟩
/-- Generation 1 starts at the bad landing's height. -/
private def origin1 : GenerationOrigin := ⟨106, 30, 300, 10, ⟨1152⟩⟩
private def origin2 : GenerationOrigin := ⟨105, 35, 350, 10, ⟨1152⟩⟩

/-- L1 block 20, with hash 5020, holds generation 0's origin; block 40 holds all three. -/
private def guest : GuestRules :=
  ⟨⟨committee, fun hash ↦ (known.find? (·.cometHash == hash)).map (·.header),
      fun height hash ↦
        (known.find? fun blk ↦ blk.header.height == height && blk.elHash == hash).map (·.input),
      setHash⟩,
    verifyVote, chainId,
    fun hash generation ↦
      if hash = 5020 then [origin0][generation]?
      else if hash = 5040 then [origin0, origin1, origin2][generation]? else none⟩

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

/-- The landings the first verifier accepts, each with the segment its guest opened. -/
private def landings : List (Statement × Segment) := [
  (⟨0, ⟨100, 900, 0⟩, at101, 501, 5020, 7, 0⟩, ⟨⟨100, 900, 0⟩, noOpenings, [b101]⟩),
  (⟨0, at101, at103, 503, 5020, 7, leafOf 102 702 802⟩,
    ⟨at101, ⟨fallbackSet, []⟩, [b102, b103]⟩),
  (⟨0, at103, ⟨104, 704, 804⟩, 504, 5020, 7, 0⟩, ⟨at103, ⟨candidate, candidate⟩, [b104]⟩),
  (⟨0, at103, at105, 505, 5020, 7, leafOf 104 704 804⟩,
    ⟨at103, ⟨candidate, candidate⟩, [b104, b105]⟩),
  (⟨2, at105, ⟨106, 716, 816⟩, 506, 5040, 7, 0⟩, ⟨at105, noOpenings, [r106]⟩)]

private def rules : LandRules :=
  ⟨leafOf, List.sum, List.sum, fun st ↦ if st ∈ landings.map Prod.fst then 1 else 0,
    fun hash proof ↦ hash == 1 && proof == [1], 8⟩

private def valid : ExecutionValid := fun st segment ↦ (st, segment) ∈ landings

/-! The premises. -/

private theorem setHash_binds (read : List Member → Prop) : guest.boundary.SetHashBinds read := by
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
  intro members others _ _ isValid otherValid
  obtain ⟨power, rfl⟩ := single members isValid
  obtain ⟨other, rfl⟩ := single others otherValid
  simp [guest, setHash]

private theorem hashes_bind (origin : GenerationOrigin) (links : List Link) :
    HashesBind guest origin links := by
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
  exact ⟨fun _ _ _ _ _ _ opened otherOpened ↦
    (only _ _ _ opened).trans (only _ _ _ otherOpened).symm, setHash_binds _⟩

private theorem opens {inbox : Inbox} {origin : GenerationOrigin} {links : List Link}
    {record : Checkpoint} {signal : Signal}
    (lands : Lands rules guest valid inbox origin links record signal) :
    PostStatesOpen guest links := by
  have each : ∀ entry ∈ landings, ∀ last ∈ entry.2.blocks.getLast?,
      guest.boundary.openParentDecision last.header.height last.elHash = some last.input := by
    decide +kernel
  exact fun link listed ↦ each (link.statement, link.segment)
    (lands.certified link listed).2.2.2.2.2

/-- This verifier accepts only the statements of `landings`, so every call that it lets through is a
certified landing. -/
private theorem certified {inbox next : Inbox} {input : LandInput} {leaves : List Hash}
    {proof : List UInt8} (accepted : land rules env inbox input leaves proof = some next) :
    LandsCertified rules guest valid env inbox input leaves := by
  have each : ∀ entry ∈ landings, ∃ origin ∈ [origin0, origin2],
      guest.openOrigin entry.1.referenceHash entry.1.generation = some origin ∧
      acceptSegment guest.boundary guest.verifyVote (guest.chainId entry.1.generation) origin [a]
        entry.2 = true ∧
      entry.2.checkpoint = entry.1.parent ∧ terminalCheckpoint entry.2 = some entry.1.terminal ∧
      entry.1.cutHash = rules.cutHash (interiorLeaves rules entry.2) := by decide +kernel
  intro generation parent isCurrent atParent
  obtain ⟨_, _, _, _, isCurrent', -, atParent', -, checks, -⟩ := land_spec.mp accepted
  obtain rfl := Option.some.inj (isCurrent'.symm.trans isCurrent)
  obtain rfl := Option.some.inj (atParent'.symm.trans atParent)
  obtain ⟨-, -, -, -, -, -, -, -, -, -, -, -, verified, -, -⟩ := checks
  generalize statement rules env _ input _ leaves = st at verified ⊢
  have listed : st ∈ landings.map Prod.fst := by
    by_cases listed : st ∈ landings.map Prod.fst
    · exact listed
    · simp [rules, listed] at verified
  obtain ⟨entry, inLandings, rfl⟩ := List.mem_map.mp listed
  obtain ⟨origin, -, opened, accepts, parent, terminal, cut⟩ := each entry inLandings
  exact ⟨origin, opened, [a], entry.2, accepts, parent, terminal, cut, inLandings⟩

/-! The history. Each state is the call's result. -/

private def fresh0 : Inbox := { owner := 20, settings := ⟨[a], 10, 1⟩, timing := ⟨1152⟩ }
private def adapters : Bridge.Adapters := ⟨fun root slot proof ↦ slot < 10 && proof == root, id⟩

/-- Two Unzen checkpoints the Inbox forwarded before the start write, the later at S. -/
private def unzen : List Saved := [⟨100, 500⟩, ⟨99, 499⟩]

/-- `land` with the verifier that accepts only `landings`. -/
private def lands (l1 : L1State) (input : LandInput) (leaves : List Hash) : L1State :=
  { l1 with inbox := (land rules env l1.inbox input leaves [1]).getD l1.inbox }
/-- `land` with a verifier that accepts everything. -/
private def lies (l1 : L1State) (input : LandInput) : L1State :=
  { l1 with inbox := (land { rules with verifyProof := fun _ _ ↦ true } env l1.inbox input []
      []).getD l1.inbox }
private def recovers (l1 : L1State) (l1Block : Nat) : L1State :=
  { l1 with inbox := (recover l1.inbox 20 l1Block (10 * l1Block)
      ⟨l1.inbox.checkpoint, l1.inbox.recoveryNonce, 400, 0⟩).getD l1.inbox }
private def calls (l1 : L1State) (call : Bridge.Call) : L1State :=
  { l1 with bridge := (Bridge.step adapters (l1StateRoot unzen l1.inbox) l1.bridge call).getD (
      l1.bridge) }

/-- `processMessage` with a proof against the root of the checkpoint at `height`. -/
private def process (message height root : Nat) (invoked : Bool) : Bridge.Call :=
  .processMessage message (some ⟨height, root, root⟩) invoked

private def started : L1State := ⟨(start fresh0 100 20 200 900).getD fresh0, ⟨fun _ ↦ .new⟩⟩
private def landedA : L1State := lands started (inputTo 100 101 701 801 20) []
private def landedB : L1State := lands landedA (inputTo 101 103 703 803 20) [leafOf 102 702 802]
private def landedC : L1State := lands landedB (inputTo 103 104 704 804 20) []
/-- Message 7 is proven against checkpoint 104 and its call fails, so it waits for a retry. -/
private def waiting : L1State := calls landedC (process 7 104 504 false)
private def landedD : L1State := lands waiting (inputTo 103 105 705 805 20) [leafOf 104 704 804]

private def lied : L1State := lies landedD (inputTo 105 106 999 998 20)
/-- Messages 8 and 9 are proven against the made-up root; 9 is paid at once. -/
private def forged : L1State := calls (calls lied (process 8 106 506 false)) (process 9 106 506 true)
private def moved : L1State := recovers forged 30
private def liedAgain : L1State := lies moved (inputTo 106 107 997 996 20)

/-- The least that `Revokes` allows. RECOV-8-27a asks for more. -/
private def revoke (trusted failed : Bridge.Contracts) : Bridge.Contracts :=
  ⟨fun message ↦ if failed.status message = .retriable ∧ trusted.status message ≠ .retriable then
    .new else failed.status message⟩

private def rolled : L1State :=
  ⟨(rollback liedAgain.inbox landedD.inbox.checkpoint).getD liedAgain.inbox,
    revoke landedD.bridge liedAgain.bridge⟩
private def recovered : L1State := recovers rolled 35
private def landedE : L1State := lands recovered (inputTo 105 106 716 816 40) []

private theorem revokes (trusted failed : Bridge.Contracts) :
    Revokes trusted failed (revoke trusted failed) := by
  intro message
  by_cases chosen : failed.status message = .retriable ∧ trusted.status message ≠ .retriable
  · exact Or.inl ⟨chosen.1, by simp [revoke, chosen]⟩
  · refine Or.inr ⟨by simp only [revoke, chosen, ite_false], fun retriable ↦ ?_⟩
    exact Decidable.not_not.mp fun other ↦ chosen ⟨retriable, other⟩

private abbrev Reaches : Option L1State → List L1State → Prop :=
  History rules guest valid adapters unzen 100 900

private theorem ran {α : Type} {result : Option α} (other : α) (accepted : result.isSome = true) :
    result = some (result.getD other) := by
  cases result with
  | none => contradiction
  | some _ => rfl

/-- A reference block whose state holds origins that states of the history held. -/
private theorem reads {reference : Nat} {states : List L1State}
    (held : ∀ generation ∈ [0, 1, 2], ∀ origin ∈
      guest.openOrigin (env.blockHash reference) generation,
        ∃ earlier ∈ states, earlier.inbox.originAt generation = some origin)
    (generation : Nat) (origin : GenerationOrigin)
    (opened : guest.openOrigin (env.blockHash reference) generation = some origin) :
    ∃ earlier ∈ states, earlier.inbox.originAt generation = some origin := by
  refine held generation ?_ origin opened
  match generation, opened with
  | 0, _ | 1, _ | 2, _ => decide
  | generation + 3, opened =>
    simp only [guest] at opened
    split at opened
    · simp at opened
    · split at opened <;> simp at opened

private theorem lands_on {l1 : L1State} {past : List L1State} {input : LandInput}
    {leaves : List Hash} (before : Reaches none (l1 :: past))
    (accepted : (land rules env l1.inbox input leaves [1]).isSome = true)
    (held : ∀ generation ∈ [0, 1, 2], ∀ origin ∈
      guest.openOrigin (env.blockHash input.l1ReferenceBlockNumber) generation,
        ∃ earlier ∈ l1 :: past, earlier.inbox.originAt generation = some origin) :
    Reaches none (lands l1 input leaves :: l1 :: past) :=
  .landed before (verifyProof := rules.verifyProof) (ran l1.inbox accepted)
    (certified (ran l1.inbox accepted)) (reads held)

private theorem lies_on {phase : Option L1State} {l1 : L1State} {past : List L1State}
    {input : LandInput} (before : Reaches phase (l1 :: past))
    (accepted : (land { rules with verifyProof := fun _ _ ↦ true } env l1.inbox input []
      []).isSome = true) :
    Reaches (some (phase.getD l1)) (lies l1 input :: l1 :: past) :=
  .failed before (ran l1.inbox accepted)

private theorem recovers_on {phase : Option L1State} {l1 : L1State} {past : List L1State}
    {l1Block : Nat} (before : Reaches phase (l1 :: past))
    (accepted : (recover l1.inbox 20 l1Block (10 * l1Block)
      ⟨l1.inbox.checkpoint, l1.inbox.recoveryNonce, 400, 0⟩).isSome = true)
    (kept : (recovers l1 l1Block).inbox.landings = l1.inbox.landings) :
    Reaches phase (recovers l1 l1Block :: l1 :: past) :=
  .called before (.recover (ran l1.inbox accepted)) kept

private theorem calls_on {phase : Option L1State} {l1 : L1State} {past : List L1State}
    {call : Bridge.Call} (before : Reaches phase (l1 :: past))
    (accepted : (Bridge.step adapters (l1StateRoot unzen l1.inbox) l1.bridge call).isSome =
      true) :
    Reaches phase (calls l1 call :: l1 :: past) :=
  .bridgeCalled before (ran l1.bridge accepted)

private abbrev trustedPast : List L1State := [waiting, landedC, landedB, landedA, started]
private abbrev failedPast : List L1State :=
  moved :: forged :: calls lied (process 8 106 506 false) :: lied :: landedD :: trustedPast

private theorem trusted_history : Reaches none (landedD :: trustedPast) := by
  refine lands_on (calls_on (lands_on (lands_on (lands_on (l1 := started) (past := []) ?_
    ?_ ?_) ?_ ?_) ?_ ?_) ?_) ?_ ?_
  · exact .start (owner := 20) (settings := ⟨[a], 10, 1⟩) (timing := ⟨1152⟩) (schedule := {})
      (nonce := 0) (l1Block := 20) (timestamp := 200) (by decide)
  all_goals decide +kernel

private theorem failed_history : Reaches (some landedD) (liedAgain :: failedPast) := by
  refine lies_on (phase := some landedD) (recovers_on (calls_on (calls_on
    (lies_on (phase := none) trusted_history ?_) ?_) ?_) ?_ ?_) ?_
  all_goals decide +kernel

private theorem rolled_history : Reaches none (rolled :: liedAgain :: failedPast) :=
  .rolledBack failed_history (ran liedAgain.inbox (by decide +kernel)) (revokes _ _)

private theorem history :
    Reaches none (landedE :: recovered :: rolled :: liedAgain :: failedPast) :=
  lands_on (recovers_on rolled_history (by decide +kernel) (by decide +kernel))
    (by decide +kernel) (by decide +kernel)

/-! What the theorems say of it. -/

example : landedE.inbox.landings =
    [⟨106, 716, 816, 2, 105⟩, ⟨105, 705, 805, 0, 104⟩, ⟨104, 704, 804, 0, 103⟩,
      ⟨103, 703, 803, 0, 101⟩, ⟨101, 701, 801, 0, 100⟩, startRecord 100 900] ∧
    landedE.inbox.signals = [⟨106, 716, 506⟩, ⟨105, 705, 505⟩, ⟨104, 704, 504⟩, ⟨103, 703, 503⟩,
      ⟨101, 701, 501⟩] := by decide +kernel

example : ∀ signal ∈ landedE.inbox.signals, ∃ record ∈ landedE.inbox.landings,
    Settled rules guest valid landedE.inbox record signal :=
  (landed_checkpoints_signed history).2

-- The hashes bind the sets here, so the committee signed each of them.
example : ∀ signal ∈ landedE.inbox.signals, ∃ record ∈ landedE.inbox.landings,
    ∃ origin originKeys links, Lands rules guest valid landedE.inbox origin links record signal ∧
      SignedByCommittee guest origin originKeys (landedBlocks links) record := fun signal listed ↦
  let ⟨record, held, ⟨origin, links, lands⟩, signed⟩ :=
    (landed_checkpoints_signed history).2 signal listed
  let ⟨originKeys, signed⟩ := signed origin links lands (hashes_bind origin links) (opens lands)
  ⟨record, held, origin, originKeys, links, lands, signed⟩

-- Three landings lead to 105 from S, past the one it overlaps, and the fallback set, which block
-- 103's post-state chose, signed it.
example : ∃ members commit, signingSet committee origin0 [a]
      (landedInput [b101, b102, b103, b104, b105]) 105 = some members ∧ members = fallbackSet ∧
    b105.commit = some commit ∧
    validCommit committee verifyVote "etna-0" 105 805 members commit = true :=
  ⟨fallbackSet, commitOn 805 105 38, by decide +kernel⟩

-- Under another generation's chain_id the same commit counts for nothing.
example : validCommit committee verifyVote "etna-2" 105 805 fallbackSet (commitOn 805 105 38) =
    false := by decide +kernel

-- The rollback restores the trusted records and landing checkpoints, and keeps generation 1.
example : rolled.inbox = { liedAgain.inbox with
    checkpoint := landedD.inbox.checkpoint, checkpointHash := landedD.inbox.checkpointHash,
    landings := landedD.inbox.landings, signals := landedD.inbox.signals,
    recoveryNonce := liedAgain.inbox.recoveryNonce + 1 } :=
  Option.some.inj ((ran liedAgain.inbox (by decide +kernel)).symm.trans
    (rollback_restores_trusted failed_history (by decide +kernel)))
example : rolled.inbox.checkpoint = 105 ∧ rolled.inbox.generation = some 1 ∧
    rolled.inbox.generationStartHeight = some 106 ∧ rolled.inbox.recoveryNonce = 2 := by
  decide +kernel

-- Right after the rollback the made-up root answers no more. The checkpoints of 105 and of S stay.
example : l1StateRoot unzen liedAgain.inbox 106 = some 506 ∧
    l1StateRoot unzen rolled.inbox 106 = none ∧ l1StateRoot unzen rolled.inbox 107 = none ∧
    l1StateRoot unzen rolled.inbox 105 = some 505 ∧
    l1StateRoot unzen rolled.inbox 100 = some 500 := by decide +kernel

-- A voided landing is no parent: in generation 2 a landing cannot start from 106 until 106 lands.
example : land { rules with verifyProof := fun _ _ ↦ true } env recovered.inbox
    (inputTo 106 107 997 996 20) [] [] = none := by decide +kernel

-- When the first landing of all is bad, the rollback returns to the start write.
example : (rollback (lies started (inputTo 100 101 999 998 20)).inbox 100).map
    (fun inbox ↦ (inbox.checkpoint, inbox.checkpointHash, inbox.landings, inbox.signals)) =
    some (100, 900, [startRecord 100 900], []) := by decide +kernel

-- Generation 1 starts above the restored checkpoint, so even a verifier that accepts everything
-- lands nothing in it. An authorization for the nonce at the rollback is dead.
example : land { rules with verifyProof := fun _ _ ↦ true } env rolled.inbox
    (inputTo 105 106 716 816 40) [] [] = none :=
  no_landing_below_start (start := 106) (by decide +kernel) (by decide +kernel) .refl rfl
example : recover rolled.inbox 20 35 350 ⟨105, 1, 400, 0⟩ = none :=
  rollback_voids_authorizations (rules := rules) (inbox := liedAgain.inbox) (height := 105)
    (ran liedAgain.inbox (by decide +kernel)) .refl (by decide +kernel)
example : ∃ generation, rolled.inbox.generation = some generation ∧
    (generation + 1 < limit48 → rolled.inbox.recoveryNonce + 1 < limit256 → 35 < limit256 →
      350 < limit256 → 350 ≤ 400 → ∃ next,
        recover { rolled.inbox with settings := ⟨[a], 10, 1⟩ } rolled.inbox.owner 35 350
          ⟨rolled.inbox.checkpoint, rolled.inbox.recoveryNonce, 400, 0⟩ = some next ∧
        next.generation = some (generation + 1) ∧ next.checkpoint = rolled.inbox.checkpoint ∧
        next.generationStartHeight = some rolled.inbox.checkpoint) :=
  history_recovers_at_checkpoint rolled_history

-- Message 7, proven before the failure, still completes on a retry. Message 8 must be proven
-- again, and right after the rollback nothing holds the root it was proven against. Message 9's
-- payment is lost.
example : rolled.bridge.status 7 = .retriable ∧ rolled.bridge.status 8 = .new ∧
    rolled.bridge.status 9 = .done := by decide +kernel
example : (Bridge.step adapters (l1StateRoot unzen landedE.inbox) landedE.bridge
      (.retryMessage 8 true)).isNone = true ∧
    (Bridge.step adapters (l1StateRoot unzen rolled.inbox) rolled.bridge
      (process 8 106 506 true)).isNone = true := by decide +kernel
example : Proven adapters unzen landedE.inbox
    (fun signal ↦ ∃ record ∈ landedE.inbox.landings,
      Settled rules guest valid landedE.inbox record signal) 7 :=
  bridge_pays_for_signed_checkpoints (call := .retryMessage 7 true) history
    (by intro first isFirst; cases Option.some.inj isFirst; rfl)
    (ran landedE.bridge (by decide +kernel)) (by decide +kernel) (by decide +kernel)

end Etna.SettlementRegression
