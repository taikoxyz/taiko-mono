import EtnaStatements.Funds
import EtnaProofs.Land
import EtnaProofs.LandingSegment
import EtnaProofs.Bridge

namespace Etna.Design.Funds
open Land L2StakingProtocol SignalService

/-- The start write leaves c = S, S's record alone and no SignalService checkpoint. -/
private theorem start_storage {owner : Nat} {settings : FallbackSettings}
    {timing : PerBlockCommittee.GenerationTiming} {schedule : RulesSchedule}
    {nonce genesisHeight l1Block timestamp startHash : Nat} {inbox : Inbox}
    (started : start { owner, settings, timing, schedule, recoveryNonce := nonce }
      genesisHeight l1Block timestamp startHash = some inbox) :
    inbox.checkpoint = genesisHeight ∧ inbox.landings = [startRecord genesisHeight startHash] ∧
      inbox.signals = [] := by
  unfold start at started
  split at started
  next =>
    obtain ⟨next, recorded, rfl⟩ := Option.map_eq_some_iff.mp started
    unfold recordOrigin at recorded
    split at recorded
    next =>
      cases Option.some.inj recorded
      exact ⟨rfl, rfl, rfl⟩
    next => contradiction
  next => contradiction

/-- A modeled call is a `land`, or keeps c, the slot 257 records and the SignalService
checkpoints. -/
private theorem step_cases {rules : LandRules} {inbox next : Inbox} (step : Step rules inbox next) :
    (∃ env input leaves proof, land rules env inbox input leaves proof = some next) ∨
      (next.checkpoint = inbox.checkpoint ∧ next.landings = inbox.landings ∧
        next.signals = inbox.signals) := by
  cases step with
  | landed accepted => exact Or.inl ⟨_, _, _, _, accepted⟩
  | recover accepted =>
    right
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
        exact ⟨rfl, rfl, rfl⟩
      next => contradiction
    next => contradiction
  | setMinTotalStake _ | setFallbackKeys _ | scheduleRules _ | scheduleStop _ =>
    exact Or.inr ⟨rfl, rfl, rfl⟩
  | invalidateRecoveryNonce accepted =>
    right
    unfold invalidateRecoveryNonce at accepted
    split at accepted
    · cases Option.some.inj accepted
      exact ⟨rfl, rfl, rfl⟩
    · contradiction

/-- Every SignalService checkpoint the landings of a reachable Inbox saved is at or below c. -/
private theorem signals_at_or_below {rules : LandRules} {genesisHeight startHash : Nat}
    {inbox : Inbox} (reachable : Reachable rules genesisHeight startHash inbox) :
    ∀ signal ∈ inbox.signals, signal.height ≤ inbox.checkpoint := by
  induction reachable with
  | start started =>
    rw [(start_storage started).2.2]
    exact fun _ listed ↦ absurd listed List.not_mem_nil
  | step _ step ih =>
    rcases step_cases step with ⟨env, input, leaves, proof, accepted⟩ | ⟨sameC, -, sameSignals⟩
    · obtain ⟨_, _, _, _, -, -, -, -, checks, rfl⟩ := land_spec.mp accepted
      intro signal listed
      rcases List.mem_cons.mp listed with rfl | old
      · exact Nat.le_refl _
      · exact Nat.le_trans (ih signal old) (Nat.le_of_lt checks.2.2.1)
    · rw [sameC, sameSignals]
      exact ih

theorem checkpoints_only_grow : Statements.CheckpointsOnlyGrow := by
  intro rules genesisHeight startHash inbox next reachable step
  rcases step_cases step with ⟨env, input, leaves, proof, accepted⟩ |
    ⟨sameC, same, sameSignals⟩
  · have below := signals_at_or_below reachable
    obtain ⟨_, _, _, _, -, -, -, -, checks, rfl⟩ := land_spec.mp accepted
    have above : inbox.checkpoint < input.lastHeight := checks.2.2.1
    refine ⟨Nat.le_of_lt above, fun height low ↦ ?_, fun height signal saved ↦ ?_⟩
    · have : (input.lastHeight == height) = false := by
        simp only [beq_eq_false_iff_ne]
        omega
      simp [Inbox.landingAt, this]
    · have listed := List.mem_of_find?_eq_some saved
      have atHeight : signal.height = height := by
        simpa using List.find?_some saved
      have : (input.lastHeight == height) = false := by
        have := below signal listed
        simp only [beq_eq_false_iff_ne]
        omega
      simp only [Inbox.signalAt, List.find?_cons, this]
      exact saved
  · refine ⟨Nat.le_of_eq sameC.symm, fun height _ ↦ ?_, fun height signal saved ↦ ?_⟩
    · simp [Inbox.landingAt, same]
    · simpa [Inbox.signalAt, sameSignals] using saved

/-- An overlapping `land` appends just the suffix above actual c. For every segment that certifies
its statement, the guest's cut binds c's EL and Comet hashes, unless one of the compared cut hashes
collides. The first block of the suffix links to that Comet hash, and the Bridge can read the new
checkpoint. `LandsCertified` says that such a segment exists. -/
theorem overlap_settles_suffix {rules : LandRules} {guest : GuestRules}
    {valid : ExecutionValid}
    {config : L2Config} {beacon : Nat → Option Hash} {atStart : List Saved}
    {genesisHeight startHash : Nat} {inbox next : Inbox}
    {env : L1Env} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    {generation : Nat} {record tip : Checkpoint} {origin : PerBlockCommittee.GenerationOrigin}
    {keys : List Hash} {segment : LandingSegment.Segment}
    (reachable : Reachable rules genesisHeight startHash inbox)
    (gen : inbox.generation = some generation)
    (atOrigin : inbox.landingAt input.parentHeight = some record)
    (atTip : inbox.landingAt inbox.checkpoint = some tip)
    (pBelow : input.parentHeight < inbox.checkpoint)
    (accepted : land rules env inbox input leaves proof = some next)
    (certifies : CertifiesSegment rules guest valid origin
      (statement rules env generation input record leaves) keys segment)
    (binding : LandingCutBinding rules inbox.checkpoint leaves tip segment) :
    let count := inbox.checkpoint - input.parentHeight
    (∃ cut : LandingSegment.SegmentBlock,
      segment.blocks[count - 1]? = some cut ∧ cut.header.height = inbox.checkpoint ∧
      cut.elHash = tip.elHash ∧ cut.cometHash = tip.cometHash) ∧
    (segment.blocks.drop count).length = input.lastHeight - inbox.checkpoint ∧
    ((segment.blocks.drop count).head?.map (·.header.lastBlockHash)) = some (some tip.cometHash) ∧
    next.checkpoint = input.lastHeight ∧
    next.landings = landedRecord (statement rules env generation input record leaves)
      inbox.checkpoint :: inbox.landings ∧
    (∀ height ≤ inbox.checkpoint, next.landingAt height = inbox.landingAt height) ∧
    (∀ height signal, inbox.signalAt height = some signal → next.signalAt height = some signal) ∧
    stateRoot config beacon (checkpointStore atStart next) input.lastHeight =
      some input.lastStateRoot := by
  obtain ⟨g, _, parent, current, hGen, _, atParent, atCurrent, checks, nextState⟩ :=
    land_spec.mp accepted
  have sameGen : g = generation := Option.some.inj (hGen.symm.trans gen)
  subst g
  have sameParent : parent = record := Option.some.inj (atParent.symm.trans atOrigin)
  subst parent
  have sameTip : current = tip := Option.some.inj (atCurrent.symm.trans atTip)
  subst current
  obtain ⟨-, -, cBelow, heightBound, -, -, leafCount, checkCut, -, -, -, -, -, rootNonzero, -⟩ :=
    checks
  have actualLeaf := checkCut.resolve_left (by omega)
  have ⟨segOK, start, _, cutHash, _⟩ := certifies
  let count := inbox.checkpoint - input.parentHeight
  let index := count - 1
  have countEq : count = index + 1 := by dsimp [index, count]; omega
  have leafInRange : index < leaves.length := by dsimp [index, count]; omega
  have leavesEq : leaves = interiorLeaves rules segment := binding.1 cutHash
  have inLeaves : index < segment.blocks.dropLast.length := by
    simpa only [leavesEq, interiorLeaves, List.length_map] using leafInRange
  have nextWithin : index + 1 < segment.blocks.length := by
    rw [List.length_dropLast] at inLeaves
    omega
  have segmentLength : segment.blocks.length = input.lastHeight - input.parentHeight := by
    have lengths := congrArg List.length leavesEq
    simp only [interiorLeaves, List.length_map, List.length_dropLast] at lengths
    omega
  have suffixLength : (segment.blocks.drop count).length = input.lastHeight - inbox.checkpoint := by
    rw [List.length_drop, segmentLength]
    dsimp [count]
    omega
  have blockWithin : index < segment.blocks.length := by omega
  have startHeight : segment.checkpoint.height = input.parentHeight :=
    congrArg PerBlockGuest.ProofCheckpoint.height start
  have atBlock := LandingSegment.accepted_segment_block_at segOK blockWithin
  have heightAtCut : segment.blocks[index].header.height = inbox.checkpoint := by
    rw [atBlock.1, startHeight]
    dsimp [index, count]
    omega
  have openedLeaf : (interiorLeaves rules segment)[index]? =
      some (rules.cutLeaf inbox.checkpoint segment.blocks[index].elHash
        segment.blocks[index].cometHash) := by
    rw [List.getElem?_eq_getElem (by simpa only [interiorLeaves, List.length_map] using inLeaves)]
    simp only [interiorLeaves, List.getElem_map, List.getElem_dropLast, heightAtCut]
  have leafEq : rules.cutLeaf inbox.checkpoint tip.elHash tip.cometHash =
      rules.cutLeaf inbox.checkpoint segment.blocks[index].elHash
        segment.blocks[index].cometHash := by
    rw [← leavesEq] at openedLeaf
    exact Option.some.inj (actualLeaf.symm.trans openedLeaf)
  obtain ⟨el, comet⟩ := binding.2 _ (List.getElem_mem blockWithin) leafEq
  have firstLinks : ((segment.blocks.drop count).head?.map (·.header.lastBlockHash)) =
      some (some tip.cometHash) := by
    rw [List.head?_eq_getElem?, List.getElem?_drop, Nat.add_zero, countEq,
      List.getElem?_eq_getElem nextWithin]
    simp only [Option.map_some, atBlock.2 nextWithin, comet]
  obtain ⟨_, priorLandings, priorSignals⟩ := checkpoints_only_grow reachable (.landed accepted)
  have readable : stateRoot config beacon (checkpointStore atStart next) input.lastHeight =
      some input.lastStateRoot := by
    rw [nextState]
    simp [stateRoot, checkpointStateRoot, checkpointStore, heightBound, rootNonzero]
  refine ⟨⟨segment.blocks[index], List.getElem?_eq_getElem blockWithin, heightAtCut, el, comet⟩,
    suffixLength, firstLinks, ?_, ?_, priorLandings, priorSignals, readable⟩
  · rw [nextState]
  · rw [nextState]
    rfl

/-- A root the L1 store answers is the state root of a checkpoint a landing saved there, or one the
store held at the start. -/
private theorem store_root {atStart : List Saved} {inbox : Inbox} {blockId : Nat} {root : Hash}
    (read : checkpointStateRoot (checkpointStore atStart inbox) blockId = some root) :
    (∃ signal, inbox.signalAt blockId = some signal ∧ signal.stateRoot = root) ∨
      ⟨blockId, root⟩ ∈ atStart := by
  unfold checkpointStateRoot at read
  split at read
  next =>
    obtain ⟨found, -⟩ := Option.filter_eq_some_iff.mp read
    obtain ⟨saved, atId, rfl⟩ := Option.map_eq_some_iff.mp found
    have height : saved.blockId = blockId := by simpa using List.find?_some atId
    rw [checkpointStore, List.find?_append, Option.or_eq_some_iff, List.find?_map] at atId
    rcases atId with landed | ⟨-, held⟩
    · obtain ⟨signal, atHeight, rfl⟩ := Option.map_eq_some_iff.mp landed
      exact Or.inl ⟨signal, by simpa [Inbox.signalAt, Function.comp_def] using atHeight, rfl⟩
    · exact Or.inr (height ▸ List.mem_of_find?_eq_some held)
  next => contradiction

/-- An accepted proof names a hop whose root the resolution returns and whose Merkle proof
checks against it. -/
private theorem verified_hop {resolveRoot : Nat → Option Hash}
    {verifyMerkle : Hash → Hash → Hash → Bool} {slot : Hash} {proof : Option HopProof}
    (verified : verifySignalReceived resolveRoot verifyMerkle slot proof = .ok ()) :
    ∃ hop, proof = some hop ∧ resolveRoot hop.blockId = some hop.rootHash ∧
      verifyMerkle hop.rootHash slot hop.merkleProof = true := by
  cases proof with
  | none => simp [verifySignalReceived] at verified
  | some hop =>
    refine ⟨hop, rfl, ?_⟩
    cases resolved : resolveRoot hop.blockId with
    | none => simp [verifySignalReceived, resolved] at verified
    | some root =>
      by_cases zero : root = 0
      · simp [verifySignalReceived, resolved, zero] at verified
      · have kept : Option.filter (· != 0) (some root) = some root := by simp [zero]
        simp only [verifySignalReceived, resolved, kept] at verified
        split at verified
        next checks =>
          simp only [Bool.and_eq_true, beq_iff_eq] at checks
          rw [← checks.1]
          exact ⟨rfl, checks.2⟩
        next => exact absurd verified (by simp [throw, throwThe, MonadExceptOf.throw])

/-- A proof that the L1 SignalService accepts checks against the state root of a checkpoint it
holds: one it held at the start, or one that a landing saved. -/
theorem verified_signal_checkpoint {atStart : List Saved} {inbox : Inbox}
    {verifyMerkle : Hash → Hash → Hash → Bool} {slot : Hash} {proof : Option HopProof}
    (verified : verifySignalReceived (checkpointStateRoot (checkpointStore atStart inbox))
      verifyMerkle slot proof = .ok ()) :
    ∃ hop, proof = some hop ∧
      ((∃ root, ⟨hop.blockId, root⟩ ∈ atStart ∧ verifyMerkle root slot hop.merkleProof = true) ∨
        ∃ signal, inbox.signalAt hop.blockId = some signal ∧
          verifyMerkle signal.stateRoot slot hop.merkleProof = true) := by
  obtain ⟨hop, isHop, resolved, merkle⟩ := verified_hop verified
  refine ⟨hop, isHop, ?_⟩
  rcases store_root resolved with ⟨signal, saved, root⟩ | held
  · exact Or.inr ⟨signal, saved, root ▸ merkle⟩
  · exact Or.inl ⟨_, held, merkle⟩

end Etna.Design.Funds
