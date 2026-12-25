import EtnaModel.Land
import EtnaProofs.L2StakingProtocol
import EtnaProofs.Encoding
import EtnaProofs.PerBlockCommittee
import EtnaProofs.NodeRun

namespace Etna.Design.Land
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol

/-- `land` accepts exactly when the current generation, its start height and the records at p
and c exist, every check of steps 1 to 5 passes and SignalService accepts the checkpoint.
Step 6 updates lastCheckpoint and writes h's slot 257 record with the actual parent c and
h's SignalService checkpoint. The call takes no caller or value. -/
theorem land_spec {rules : LandRules} {env : L1Env} {inbox next : Inbox} {input : LandInput}
    {leaves : List Hash} {proof : List UInt8} :
    land rules env inbox input leaves proof = some next ↔
      ∃ generation start origin current,
        inbox.generation = some generation ∧ inbox.generationStartHeight = some start ∧
        inbox.landingAt input.parentHeight = some origin ∧
        inbox.landingAt inbox.checkpoint = some current ∧
        (start ≤ input.parentHeight ∧ input.parentHeight ≤ inbox.checkpoint ∧
          inbox.checkpoint < input.lastHeight ∧ input.lastHeight < limit48 ∧
          input.lastHeight - input.parentHeight ≤ rules.maxBatchBlocks ∧
          origin.elHash ≠ 0 ∧
          leaves.length = input.lastHeight - input.parentHeight - 1 ∧
          (inbox.checkpoint ≤ input.parentHeight ∨
            leaves[inbox.checkpoint - input.parentHeight - 1]? = some
              (rules.cutLeaf inbox.checkpoint current.elHash current.cometHash)) ∧
          input.l1ReferenceBlockNumber < env.blockNumber ∧
          env.blockHash input.l1ReferenceBlockNumber ≠ 0 ∧
          1 ≤ env.blobs.length ∧ env.blobs.length ≤ 6 ∧
          rules.verifyProof
            (rules.statementHash (statement rules env generation input origin leaves)) proof =
              true ∧ input.lastStateRoot ≠ 0 ∧ env.signalServiceWriteOK = true) ∧
        next = { inbox with
          checkpoint := input.lastHeight, checkpointHash := input.lastBlockHash,
          landings := ⟨input.lastHeight, input.lastBlockHash, input.lastCometHash,
            generation, inbox.checkpoint⟩ :: inbox.landings,
          signals := ⟨input.lastHeight, input.lastBlockHash, input.lastStateRoot⟩ ::
            inbox.signals } := by
  unfold land
  constructor
  · intro accepted
    split at accepted
    next generation start origin current hGen hStart hOrigin hCurrent =>
      dsimp only at accepted
      split at accepted
      next checks =>
        exact ⟨generation, start, origin, current, hGen, hStart, hOrigin, hCurrent, checks,
          (Option.some.inj accepted).symm⟩
      next => contradiction
    next => contradiction
  · rintro ⟨generation, start, origin, current, hGen, hStart, hOrigin, hCurrent, checks, rfl⟩
    rw [hGen, hStart, hOrigin, hCurrent]
    dsimp only
    exact ite_eq_left checks

/-- A failed checkpoint write reverts the entire landing, including its Inbox updates. -/
theorem land_checkpoint_write_reverts {rules : LandRules} {env : L1Env} {inbox : Inbox}
    {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    (failed : input.lastStateRoot = 0 ∨ env.signalServiceWriteOK = false) :
    (land rules env inbox input leaves proof).getD inbox = inbox := by
  cases result : land rules env inbox input leaves proof with
  | none => rfl
  | some next =>
    obtain ⟨_, _, _, _, _, _, _, _, checks, _⟩ := land_spec.mp result
    obtain ⟨-, -, -, -, -, -, -, -, -, -, -, -, -, root, writer⟩ := checks
    rcases failed with zero | denied
    · exact (root zero).elim
    · rw [denied] at writer
      contradiction

/-- An accepted transaction can use the same input, cuts, blobs and proof after a competing
landing, provided its reference and origin remain valid and the new frontier matches its cut. -/
theorem land_reuses_proof_at_cut {rules : LandRules} {preparedEnv env : L1Env}
    {base prepared inbox : Inbox} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    {tip : Checkpoint}
    (preparedOK : land rules preparedEnv base input leaves proof = some prepared)
    (sameGeneration : inbox.generation = base.generation)
    (sameStart : inbox.generationStartHeight = base.generationStartHeight)
    (sameOrigin : inbox.landingAt input.parentHeight = base.landingAt input.parentHeight)
    (sameReference : env.blockHash input.l1ReferenceBlockNumber =
      preparedEnv.blockHash input.l1ReferenceBlockNumber)
    (sameBlobs : env.blobs = preparedEnv.blobs)
    (past : input.l1ReferenceBlockNumber < env.blockNumber)
    (writer : env.signalServiceWriteOK = true)
    (frontier : MatchesLandingCut rules inbox input leaves tip) :
    ∃ next, land rules env inbox input leaves proof = some next := by
  obtain ⟨generation, start, origin, _, hGen, hStart, hOrigin, _, checks, _⟩ :=
    land_spec.mp preparedOK
  obtain ⟨startLe, -, -, bounded, batch, elNonzero, length, -, -, readable,
    blobsLow, blobsHigh, verified, rootNonzero, -⟩ := checks
  obtain ⟨atTip, overlap, beforeEnd, cut⟩ := frontier
  have sameStatement : statement rules env generation input origin leaves =
      statement rules preparedEnv generation input origin leaves := by
    simp only [statement, sameReference, sameBlobs]
  have accepted : rules.verifyProof
      (rules.statementHash (statement rules env generation input origin leaves)) proof = true := by
    simpa only [sameStatement] using verified
  refine ⟨_, land_spec.mpr ⟨generation, start, origin, tip, sameGeneration.trans hGen,
    sameStart.trans hStart, sameOrigin.trans hOrigin, atTip, ?_, rfl⟩⟩
  exact ⟨startLe, Nat.le_of_lt overlap, beforeEnd, bounded, batch, elNonzero, length,
    Or.inr cut, past, by simpa only [sameReference] using readable,
    by simpa only [sameBlobs] using blobsLow, by simpa only [sameBlobs] using blobsHigh,
    accepted, rootNonzero, writer⟩

/-- Derive the overlap binding for the frontier leaf and packed list of interior leaves. -/
theorem landingCutBinding_of_keccak {rules : LandRules} {keccak : Encoding.Keccak256}
    {c : Nat} {leaves : List Hash} {tip : Checkpoint}
    (enc : CutEncodingMatches rules keccak)
    (leavesFit : ∀ leaf ∈ leaves, leaf < limit256)
    (elFits : tip.elHash < limit256) (cometFits : tip.cometHash < limit256)
    (binding : CutKeccakBinding keccak c leaves tip) :
    LandingCutBinding rules c leaves tip := by
  obtain ⟨leafEncoding, cutEncoding⟩ := enc
  constructor
  · intro other otherFits same
    rw [cutEncoding, Encoding.hashCut, Encoding.hashCut] at same
    exact Encoding.packedCutLeaves_injective leavesFit otherFits
      (binding.1 other otherFits (Fin.ext same))
  · intro elHash cometHash elFits' cometFits' same
    rw [leafEncoding, Encoding.hashCutLeaf, Encoding.hashCutLeaf] at same
    exact Encoding.cutLeafPreimage_fields elFits cometFits elFits' cometFits'
      (binding.2 _ _ elFits' cometFits' (Fin.ext same))

private theorem landingAt_height {inbox : Inbox} {height : Nat} {record : Checkpoint}
    (found : inbox.landingAt height = some record) : record.height = height := by
  have := List.find?_some found
  simpa using this

/-- The facts that recovery and the next landing need, in every reachable state. The record
at c has a nonzero EL hash when `strict` holds. -/
private def Invariant (strict : Prop) (inbox : Inbox) : Prop :=
  ∃ generation record, inbox.generation = some generation ∧
    (∀ entry ∈ inbox.origins, entry.1 ≤ generation) ∧
    inbox.timing.fitsStorage = true ∧ inbox.checkpoint < limit48 ∧
    inbox.landingAt inbox.checkpoint = some record ∧ (strict → record.elHash ≠ 0) ∧
    ∀ parent ∈ inbox.landings, parent.height ≤ inbox.checkpoint ∧
      ∀ start, inbox.generationStartHeight = some start → start < parent.height →
        parent.generation = generation

private theorem start_invariant {strict : Prop} {owner : Nat} {settings : FallbackSettings}
    {timing : GenerationTiming} {schedule : RulesSchedule}
    {nonce height l1Block timestamp hash : Nat} {inbox : Inbox}
    (started : start { owner, settings, timing, schedule, recoveryNonce := nonce }
      height l1Block timestamp hash = some inbox) : Invariant strict inbox := by
  unfold start at started
  split at started
  next checks =>
    obtain ⟨next, recorded, rfl⟩ := Option.map_eq_some_iff.mp started
    unfold recordOrigin at recorded
    split at recorded
    next fits =>
      cases Option.some.inj recorded
      simp only [Bool.and_eq_true, decide_eq_true_eq] at fits
      simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at checks
      refine ⟨0, ⟨height, hash, 0, 0, height⟩, rfl, by simp, fits.1.2, fits.2.1,
        by simp [Inbox.landingAt], fun _ ↦ checks.1.2, ?_⟩
      simp
    next => contradiction
  next => contradiction

private theorem land_invariant {strict : Prop} {rules : LandRules} {env : L1Env}
    {inbox next : Inbox} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    (hashes : strict → LandedHashNonzero rules) (inv : Invariant strict inbox)
    (accepted : land rules env inbox input leaves proof = some next) : Invariant strict next := by
  obtain ⟨generation, _, origin, _, hGen, -, -, -, checks, rfl⟩ := land_spec.mp accepted
  obtain ⟨-, -, advanced, bound, -, -, -, -, -, -, -, -, verified, -, -⟩ := checks
  obtain ⟨g, _, hg, origins, fits, -, -, -, records⟩ := inv
  refine ⟨g, ⟨input.lastHeight, input.lastBlockHash, input.lastCometHash,
    generation, inbox.checkpoint⟩, hg, origins, fits, bound,
    by simp [Inbox.landingAt], fun s ↦ hashes s _ _ verified, ?_⟩
  intro parent listed
  rcases List.mem_cons.mp listed with rfl | old
  · exact ⟨Nat.le_refl _, fun _ _ _ ↦ Option.some.inj (hGen.symm.trans hg)⟩
  · obtain ⟨bound, written⟩ := records parent old
    exact ⟨Nat.le_trans bound (Nat.le_of_lt advanced), written⟩

private theorem recover_invariant {strict : Prop} {inbox next : Inbox}
    {caller l1Block timestamp : Nat} {authorization : RecoveryAuthorization}
    (inv : Invariant strict inbox)
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    Invariant strict next := by
  obtain ⟨g, record, hg, origins, fits, bound, recordAt, nonzero, records⟩ := inv
  unfold recover at accepted
  rw [hg] at accepted
  simp only [Option.bind_eq_bind, Option.bind_some] at accepted
  split at accepted
  next checks =>
    obtain ⟨recorded, written, equal⟩ := Option.bind_eq_some_iff.mp accepted
    cases Option.some.inj equal
    unfold recordOrigin at written
    split at written
    next =>
      cases Option.some.inj written
      refine ⟨g + 1, record, rfl, ?_, fits, bound, recordAt, nonzero, ?_⟩
      · intro entry listed
        rcases List.mem_cons.mp listed with same | old
        · simp [same]
        · exact Nat.le_succ_of_le (origins entry old)
      · intro parent listed
        have below := (records parent listed).1
        refine ⟨below, fun start atStart above ↦ ?_⟩
        simp [Inbox.generationStartHeight, Inbox.originAt] at atStart
        omega
    next => contradiction
  next => contradiction

private theorem invalidate_invariant {strict : Prop} {inbox next : Inbox} {caller expected : Nat}
    (inv : Invariant strict inbox)
    (accepted : invalidateRecoveryNonce inbox caller expected = some next) :
    Invariant strict next := by
  unfold invalidateRecoveryNonce at accepted
  split at accepted
  · cases Option.some.inj accepted
    exact inv
  · contradiction

private theorem reachable_invariant {rules : LandRules} {strict : Prop}
    {genesisHeight startHash : Nat} {inbox : Inbox} (hashes : strict → LandedHashNonzero rules)
    (reachable : Reachable rules genesisHeight startHash inbox) : Invariant strict inbox := by
  induction reachable with
  | start started => exact start_invariant started
  | step _ step ih =>
    cases step with
    | landed accepted => exact land_invariant hashes ih accepted
    | recover accepted => exact recover_invariant ih accepted
    | setMinTotalStake _ | setFallbackKeys _ | scheduleRules _ | scheduleStop _ => exact ih
    | invalidateRecoveryNonce accepted => exact invalidate_invariant ih accepted

/-- Above the start, a retained parent must belong to the current generation. The start
record itself can belong to an older one (LAND-6.1-10, step 2). -/
theorem reachable_parent_generation {rules : LandRules} {genesisHeight startHash : Nat}
    {inbox : Inbox} {generation start height : Nat} {parent : Checkpoint}
    (reachable : Reachable rules genesisHeight startHash inbox)
    (current : inbox.generation = some generation)
    (origin : inbox.generationStartHeight = some start)
    (found : inbox.landingAt height = some parent) (bound : start ≤ height) :
    parent.generation = generation ∨ height = start := by
  obtain ⟨g, _, hg, -, -, -, -, -, records⟩ :=
    reachable_invariant (strict := False) False.elim reachable
  rcases Nat.eq_or_lt_of_le bound with same | above
  · exact Or.inr same.symm
  · have written := (records parent (List.mem_of_find?_eq_some found)).2 start origin
    rw [landingAt_height found] at written
    exact Or.inl ((written above).trans (Option.some.inj (hg.symm.trans current)))

/-- The recovery nonce never decreases. A matching nonce fixes the generation throughout
a run of Inbox calls, even when another call advances the checkpoint (RECOV-8.3-3). -/
theorem same_nonce_same_generation {rules : LandRules} {initial final : Inbox}
    (steps : Steps rules initial final) :
    initial.recoveryNonce ≤ final.recoveryNonce ∧
      (initial.recoveryNonce = final.recoveryNonce → initial.generation = final.generation) := by
  induction steps with
  | refl => exact ⟨Nat.le_refl _, fun _ ↦ rfl⟩
  | @step inbox next _ step ih =>
    suffices next.recoveryNonce = inbox.recoveryNonce + 1 ∨
        (next.recoveryNonce = inbox.recoveryNonce ∧ next.generation = inbox.generation) by
      rcases this with advanced | ⟨nonce, generation⟩
      · have := ih.1
        exact ⟨by omega, fun same ↦ by omega⟩
      · rw [nonce, generation]
        exact ih
    cases step with
    | landed accepted =>
      obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
      exact Or.inr ⟨rfl, rfl⟩
    | recover accepted =>
      obtain ⟨_, -, -, -, -, advanced⟩ := recover_origin_at_checkpoint accepted
      exact Or.inl advanced
    | setMinTotalStake _ | setFallbackKeys _ | scheduleRules _ | scheduleStop _ =>
      exact Or.inr ⟨rfl, rfl⟩
    | invalidateRecoveryNonce accepted =>
      unfold invalidateRecoveryNonce at accepted
      split at accepted
      · cases Option.some.inj accepted
        exact Or.inl rfl
      · contradiction

/-- With every recorded generation at most the current one, recovery records the next. -/
theorem recover_succeeds {inbox : Inbox} {settings : FallbackSettings}
    {generation l1Block timestamp validUntil : Nat}
    (current : inbox.generation = some generation)
    (origins : ∀ entry ∈ inbox.origins, entry.1 ≤ generation)
    (fits : inbox.timing.fitsStorage = true) (bound : inbox.checkpoint < limit48)
    (generationBound : generation + 1 < limit48) (nonceBound : inbox.recoveryNonce + 1 < limit256)
    (l1Bound : l1Block < limit256) (timeBound : timestamp < limit256)
    (fresh : timestamp ≤ validUntil) :
    recover { inbox with settings } inbox.owner l1Block timestamp
        ⟨inbox.checkpoint, inbox.recoveryNonce, validUntil, 0⟩ =
      some { inbox with
        settings, generation := some (generation + 1), recoveryNonce := inbox.recoveryNonce + 1,
        schedule := { inbox.schedule with stopTime := 0 },
        origins := (generation + 1,
          ⟨inbox.checkpoint, l1Block, timestamp, settings.keysHash, inbox.timing⟩) ::
            inbox.origins } := by
  have absent : inbox.origins.find? (fun entry ↦ entry.1 == generation + 1) = none := by
    simp only [List.find?_eq_none, beq_iff_eq]
    intro entry listed same
    have := origins entry listed
    omega
  simp [recover, recordOrigin, Inbox.originAt, current, absent, fits, bound, l1Bound, timeBound,
    fresh, generationBound, nonceBound]

/-- Recovery path one (RECOV-8-21). From every reachable state, the owner's
`recoverWithFallback`, authorized for c and the current nonce with rules zero and executed by
`validUntil`, succeeds while the generation, the nonce and R's number and timestamp fit their
words. It records the next generation's origin at c with the fallback key hash the Inbox holds,
sets `minTotalStake` to the sentinel, keeps c and consumes the nonce. -/
theorem reachable_recoverWithFallback {rules : LandRules} {genesisHeight startHash : Nat}
    {inbox : Inbox} (reachable : Reachable rules genesisHeight startHash inbox) :
    ∃ generation, inbox.generation = some generation ∧
      ∀ l1Block timestamp validUntil, generation + 1 < limit48 →
        inbox.recoveryNonce + 1 < limit256 → l1Block < limit256 → timestamp < limit256 →
        timestamp ≤ validUntil →
        ∃ next, recoverWithFallback inbox inbox.owner l1Block timestamp
            ⟨inbox.checkpoint, inbox.recoveryNonce, validUntil, 0⟩ = some next ∧
          next.generation = some (generation + 1) ∧
          next.originAt (generation + 1) =
            some ⟨inbox.checkpoint, l1Block, timestamp, inbox.settings.keysHash, inbox.timing⟩ ∧
          next.settings.minTotalStake = forceFallback ∧ next.checkpoint = inbox.checkpoint ∧
          next.recoveryNonce = inbox.recoveryNonce + 1 := by
  obtain ⟨generation, _, current, origins, fits, bound, -⟩ :=
    reachable_invariant (strict := False) False.elim reachable
  refine ⟨generation, current, fun l1Block timestamp validUntil gBound nBound lBound tBound
    fresh ↦ ?_⟩
  have sentinel : setMinTotalStake inbox.owner inbox.owner inbox.settings (limit256 - 1) =
      some { inbox.settings with minTotalStake := limit256 - 1 } := by
    simp [setMinTotalStake, limit256]
  simp only [recoverWithFallback, sentinel, Option.bind_eq_bind, Option.bind_some,
    recover_succeeds current origins fits bound gBound nBound lBound tBound fresh]
  exact ⟨_, rfl, rfl, by simp [Inbox.originAt], rfl, rfl, rfl⟩

/-- Recovery path two (RECOV-8-22). From every reachable state, the owner's
`setFallbackKeys(keys)` with valid keys followed by `recover`, authorized as above, succeeds
under the same bounds. The new origin record at c holds the new keys' hash, which opens to
exactly those keys at power 1. -/
theorem reachable_setFallbackKeys_recover {rules : LandRules} {genesisHeight startHash : Nat}
    {inbox : Inbox} (reachable : Reachable rules genesisHeight startHash inbox) :
    ∃ generation, inbox.generation = some generation ∧
      ∀ (committee : Rules) (keys : List Hash) l1Block timestamp validUntil,
        validFallbackKeys committee keys = true → committee.hashFallbackKeys keys < limit256 →
        generation + 1 < limit48 → inbox.recoveryNonce + 1 < limit256 → l1Block < limit256 →
        timestamp < limit256 → timestamp ≤ validUntil →
        ∃ settings next,
          setFallbackKeys committee inbox.owner inbox.owner inbox.settings keys = some settings ∧
          recover { inbox with settings } inbox.owner l1Block timestamp
            ⟨inbox.checkpoint, inbox.recoveryNonce, validUntil, 0⟩ = some next ∧
          next.generation = some (generation + 1) ∧
          next.originAt (generation + 1) = some
            ⟨inbox.checkpoint, l1Block, timestamp, committee.hashFallbackKeys keys, inbox.timing⟩ ∧
          fallback committee (committee.hashFallbackKeys keys) keys =
            some (keys.map fun key ↦ ⟨key, 1⟩) := by
  obtain ⟨generation, _, current, origins, fits, bound, -⟩ :=
    reachable_invariant (strict := False) False.elim reachable
  refine ⟨generation, current, fun committee keys l1Block timestamp validUntil valid hashBound
    gBound nBound lBound tBound fresh ↦ ?_⟩
  have set : setFallbackKeys committee inbox.owner inbox.owner inbox.settings keys =
      some { inbox.settings with keys, keysHash := committee.hashFallbackKeys keys } := by
    simp [setFallbackKeys, hashBound, valid]
  refine ⟨_, _, set, recover_succeeds current origins fits bound gBound nBound lBound tBound
    fresh, rfl, by simp [Inbox.originAt], ?_⟩
  simp [fallback, hashBound, valid]

/-- A recovery keeps the slot 257 records. -/
private theorem recover_frame {inbox next : Inbox} {caller l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization}
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    next.landings = inbox.landings := by
  unfold recover at accepted
  obtain ⟨generation, _, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  next =>
    obtain ⟨recorded, written, equal⟩ := Option.bind_eq_some_iff.mp rest
    cases Option.some.inj equal
    unfold recordOrigin at written
    split at written
    next =>
      cases Option.some.inj written
      rfl
    next => contradiction
  next => contradiction

private theorem recover_keeps {inbox recovered : Inbox} {settings : FallbackSettings}
    {caller l1Block timestamp : Nat} {authorization : RecoveryAuthorization}
    (accepted : recover { inbox with settings } caller l1Block timestamp authorization =
      some recovered) :
    ∃ generation, inbox.generation = some generation ∧
    recovered.generation = some (generation + 1) ∧
    (∃ origin, recovered.originAt (generation + 1) = some origin ∧
      origin.height = inbox.checkpoint) ∧
    recovered.checkpoint = inbox.checkpoint ∧ recovered.landings = inbox.landings := by
  obtain ⟨g, current, generation, origin, checkpoint, -⟩ :=
    recover_origin_at_checkpoint accepted
  have records := recover_frame accepted
  exact ⟨g, current, generation, ⟨_, origin, rfl⟩, checkpoint, records⟩

/-- Either recovery path moves to the next generation, whose origin is at c, and keeps c
and the slot 257 records. -/
private theorem recovery_keeps {committee : Rules} {inbox recovered : Inbox}
    {l1Block timestamp : Nat} {authorization : RecoveryAuthorization}
    (recovery : Recovery committee inbox l1Block timestamp authorization recovered) :
    ∃ generation, inbox.generation = some generation ∧
    recovered.generation = some (generation + 1) ∧
    (∃ origin, recovered.originAt (generation + 1) = some origin ∧
      origin.height = inbox.checkpoint) ∧
    recovered.checkpoint = inbox.checkpoint ∧ recovered.landings = inbox.landings := by
  cases recovery with
  | withFallback accepted =>
    obtain ⟨settings, -, accepted⟩ := Option.bind_eq_some_iff.mp accepted
    exact recover_keeps accepted
  | newKeys _ accepted => exact recover_keeps accepted

/-- Recoverability (H4'). From every reachable state, after either recovery path, the landing
(c, c + 1] of the new generation's first block is accepted and moves c to c + 1. The proof
builds that one-block segment and takes its proof from `ProofComplete`; it does not assume
that `land` succeeds.

The premises are explicit: `hashes` and `complete` about the verifier; more than 2/3 of the
origin's fallback keys sign c + 1 (`signs`); a valid block c + 1 exists (`executes`); L1 is
live (`l1`); c + 1 fits uint48 and `maxBatchBlocks` is at least 1. None is about the old
generation: the statement takes no L2 staking state, validator set or pending update, the
landing opens no set at its origin, and c + 1's post-state words `next.block.input` are free. -/
theorem recovery_lands_again {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {genesisHeight startHash : Nat} {inbox recovered : Inbox} {l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization} {env : L1Env} {originKeys : List Hash}
    {next : NextBlock}
    (hashes : LandedHashNonzero rules) (complete : ProofComplete rules guest valid)
    (reachable : Reachable rules genesisHeight startHash inbox)
    (recovery : Recovery guest.boundary.committee inbox l1Block timestamp authorization recovered)
    {generation : Nat} (current : inbox.generation = some generation)
    (signs : FallbackSigns guest recovered (generation + 1) originKeys next.block)
    (executes : ExecutionLive rules valid env recovered (generation + 1) next)
    (l1 : L1Live guest env recovered (generation + 1) next.reference)
    (heightBound : inbox.checkpoint + 1 < limit48) (batch : 1 ≤ rules.maxBatchBlocks) :
    ∃ proof landed,
      land rules env recovered (next.input inbox.checkpoint) [] proof = some landed ∧
      landed.checkpoint = inbox.checkpoint + 1 ∧
      landed.generation = some (generation + 1) := by
  obtain ⟨-, record, -, -, -, -, recordAt, nonzero, -⟩ :=
    reachable_invariant (strict := LandedHashNonzero rules) id reachable
  obtain ⟨g, hg, recGen, ⟨origin, recOrigin, originHeight⟩, recC, recLandings⟩ :=
    recovery_keeps recovery
  cases Option.some.inj (hg.symm.trans current)
  have recordAt' : recovered.landingAt recovered.checkpoint = some record := by
    simpa [Inbox.landingAt, recC, recLandings] using recordAt
  have recordHeight : record.height = inbox.checkpoint := landingAt_height recordAt
  obtain ⟨origin', members, commit, origin'At, opened, headerOpens, header, commitAt, quorum⟩ :=
    signs
  rw [recOrigin] at origin'At
  cases origin'At
  obtain ⟨record', record'At, executed, nonzeroRoot⟩ := executes
  rw [recordAt'] at record'At
  cases record'At
  obtain ⟨past, readable, holds, blobsLow, blobsHigh, writer⟩ := l1
  rw [recOrigin] at holds
  rw [recC] at executed
  rw [originHeight] at quorum
  have certified : Certified rules guest valid origin
      (statement rules env (generation + 1) (next.input inbox.checkpoint) record []) := by
    refine ⟨originKeys, next.segment record, ?_, ?_, ?_, ?_, executed⟩
    · simp [acceptSegment, acceptBlocks, acceptBlock, NextBlock.segment, header, headerOpens,
        segmentSet, boundarySets, originHeight, recordHeight, opened, checkRequiredCommit,
        commitRequired, commitAt, statement, quorum]
    · simp [NextBlock.segment, statement, NextBlock.input, recordHeight]
    · simp [terminalCheckpoint, NextBlock.segment, statement, NextBlock.input, header,
        originHeight]
    · simp [interiorLeaves, NextBlock.segment, statement, NextBlock.input]
  obtain ⟨proof, verified⟩ := complete _ origin holds certified
  have start : recovered.generationStartHeight = some inbox.checkpoint := by
    simp [Inbox.generationStartHeight, recGen, recOrigin, originHeight]
  have originRecord : recovered.landingAt (next.input inbox.checkpoint).parentHeight =
      some record := by
    simpa [NextBlock.input, recC] using recordAt'
  refine ⟨proof, _, land_spec.mpr ⟨generation + 1, inbox.checkpoint, record,
    record, recGen, start, originRecord, recordAt', ?_, rfl⟩, rfl, recGen⟩
  rw [recC]
  exact ⟨Nat.le_refl _, Nat.le_refl _, Nat.lt_succ_self _, heightBound,
    show inbox.checkpoint + 1 - inbox.checkpoint ≤ _ by omega, nonzero hashes,
    show 0 = inbox.checkpoint + 1 - inbox.checkpoint - 1 by omega, Or.inl (Nat.le_refl _),
    past, readable, blobsLow, blobsHigh, verified, nonzeroRoot, writer⟩

private theorem landedInput_some {blocks : List SegmentBlock} {height : Nat}
    {input : DecisionInput} (read : landedInput blocks height = some input) :
    ∃ b ∈ blocks, b.input = input := by
  obtain ⟨b, found, rfl⟩ := Option.map_eq_some_iff.mp read
  exact ⟨b, List.mem_of_find?_eq_some found, rfl⟩

/-- A decision whose anchor holds the sentinel opens the fallback keys it was given. -/
private theorem sentinel_decision {rules : Rules} {height : Nat} {input : DecisionInput}
    {keysHash : Hash} {keys : List Hash} {members : List Member}
    (anchor : input.anchor = ⟨forceFallback, keysHash⟩) (given : input.fallbackKeys = keys)
    (decided : decision rules height input.snapshot input.anchor input.fallbackKeys = some members) :
    fallback rules keysHash keys = some members := by
  by_cases wellFormed : height < limit48 ∧ input.anchor.minTotalStake < limit256 ∧
      input.anchor.fallbackKeysHash < limit256
  · rw [decision_forceFallback _ _ _ _ _ wellFormed (by rw [anchor]), anchor, given] at decided
    exact decided
  · unfold decision at decided
    rw [ite_eq_right wellFormed] at decided
    contradiction

/-- After the owner's `recoverWithFallback`, while every landed block's anchor proves the
sentinel and the fallback key hash the new origin holds, with that origin's key list, the guest's
set at every landed height of the new generation is that fallback key set, and the node holds
exactly its keys at power 1 to sign that height, whatever L2 staking state the run starts from and
whatever its block-start calls do (COMM-4.3-3a). A later `setFallbackKeys` keeps the sentinel but
ends this premise. It composes `NodeRun.node_signs_landed` with `decision_forceFallback`; the other
premises are that theorem's. -/
theorem recovered_run_signed_by_fallback {rules : BoundaryRules} {verify : VerifyVote}
    {chainId : String} {address : Hash → Nat} {inbox recovered : Inbox}
    {caller l1Block timestamp : Nat} {authorization : RecoveryAuthorization}
    {origin : GenerationOrigin} {originKeys : List Hash} {staking : L2Staking.State}
    {genesis : ValidatorState.CommitState} {blocks : List NodeRun.BlockInput}
    {trace : List NodeRun.NodeBlock} {start : Segment} {run : List Segment}
    (recovery : recoverWithFallback inbox caller l1Block timestamp authorization = some recovered)
    {generation : Nat} (current : inbox.generation = some generation)
    (recorded : recovered.originAt (generation + 1) = some origin)
    (addressLossless : NodeRun.lossless address
      (NodeRun.signingKeys rules.committee origin originKeys (NodeRun.nodeInput trace)))
    (started : genesisValidators rules.committee address origin originKeys = some genesis)
    (ran : NodeRun.nodeRun rules.committee address origin (generation + 1) staking
      genesis blocks = some trace)
    (setHashBinds : rules.SetHashBinds (setsRead rules origin originKeys (start :: run)))
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run,
      acceptSegment rules verify chainId origin originKeys seg = true)
    (sameExecution : ∀ b ∈ (start :: run).flatMap Segment.blocks,
      NodeRun.nodeInput trace b.header.height = some b.input)
    (sentinel : ∀ b ∈ (start :: run).flatMap Segment.blocks,
      b.input.anchor = ⟨forceFallback, inbox.settings.keysHash⟩ ∧ b.input.fallbackKeys = originKeys)
    {blk : SegmentBlock} (landed : blk ∈ (start :: run).flatMap Segment.blocks) :
    ∃ members, fallback rules.committee inbox.settings.keysHash originKeys = some members ∧
      signingSet rules.committee origin originKeys
          (landedInput ((start :: run).flatMap Segment.blocks)) blk.header.height = some members ∧
      ∃ s ∈ genesis :: trace.map NodeRun.NodeBlock.validators, s.height + 1 = blk.header.height ∧
        s.current = ValidatorState.ordered (cometValidators address members) := by
  obtain ⟨members, guestSet, -, s, member, height, signed⟩ := NodeRun.node_signs_landed
    addressLossless started ran setHashBinds postStateOpening fromOrigin chained accepted
    sameExecution landed
  refine ⟨members, ?_, guestSet, s, member, height, signed⟩
  have keysHash : origin.fallbackKeysHash = inbox.settings.keysHash := by
    obtain ⟨settings, sentinelSet, accepted⟩ := Option.bind_eq_some_iff.mp recovery
    obtain ⟨g, hg, -, written, -⟩ := recover_origin_at_checkpoint accepted
    have same : g = generation := Option.some.inj (hg.symm.trans current)
    subst g
    rw [recorded] at written
    cases Option.some.inj written
    unfold setMinTotalStake at sentinelSet
    split at sentinelSet
    · cases Option.some.inj sentinelSet
      rfl
    · contradiction
  unfold signingSet at guestSet
  split at guestSet
  · contradiction
  split at guestSet
  · rw [← keysHash]
    exact guestSet
  obtain ⟨input, read, decided⟩ := Option.bind_eq_some_iff.mp guestSet
  obtain ⟨b, bIn, rfl⟩ := landedInput_some read
  obtain ⟨anchor, keys⟩ := sentinel b bIn
  exact sentinel_decision anchor keys decided

end Etna.Design.Land
