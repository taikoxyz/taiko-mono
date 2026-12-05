import EtnaModel.Funds
import EtnaProofs.Land
import EtnaProofs.Forced
import EtnaProofs.LandingSegment
import EtnaProofs.Bridge

namespace Etna.Design.Funds
open Land L2StakingProtocol SignalService

/-- The start write leaves c = S, S's record alone and no SignalService checkpoint. -/
private theorem start_storage {owner : Nat} {settings : FallbackSettings}
    {timing : PerBlockCommittee.GenerationTiming} {nonce genesisHeight l1Block timestamp startHash : Nat}
    {inbox : Inbox}
    (started : start { owner, settings, timing, recoveryNonce := nonce } genesisHeight l1Block
      timestamp startHash = some inbox) :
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

/-- A modeled call is a `land`, or keeps c, the slot 285 records and the SignalService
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
  | setMinTotalStake _ => exact Or.inr ⟨rfl, rfl, rfl⟩
  | setFallbackKeys _ => exact Or.inr ⟨rfl, rfl, rfl⟩
  | invalidateRecoveryNonce accepted =>
    right
    unfold invalidateRecoveryNonce at accepted
    split at accepted
    · cases Option.some.inj accepted
      exact ⟨rfl, rfl, rfl⟩
    · contradiction
  | saveForcedInclusion accepted =>
    right
    unfold saveForcedInclusion at accepted
    split at accepted
    · cases Option.some.inj accepted
      exact ⟨rfl, rfl, rfl⟩
    · contradiction

/-- Custody (H1'). In every reachable Inbox state, every retained slot 285 record ends a chain
of certified landings from the record the start write left at S with the start's hash, and so
does every SignalService checkpoint the Inbox saved, at its landing's terminal height, EL hash
and state root. A recovery generation's first landing starts at the record retained at c, which
the chain already reaches, so a recovery adds no root.

The premises are `VerifierSound` and the start write `reachable` begins with. None is about
consensus: no honest majority, signer count or stake, so the chain holds whatever the committee
or the fallback key set signs. That (S, the start's hash) is the block the chain continues is
the start write's own authenticity: on a new network the DAO's initialization writes the
genesis hash (START-10-5); on a switching network `setOrigin` takes the Unzen Inbox's last
finalized hash, which the Unzen proofs authenticate, at the height the multisig names
(LAND-6.1-8a). -/
theorem reachable_checkpoints_certified {rules : LandRules} {guest : GuestRules}
    {valid : ExecutionValid} {genesisHeight startHash : Nat} {inbox : Inbox}
    (sound : VerifierSound rules guest valid)
    (reachable : Reachable rules genesisHeight startHash inbox) :
    (∀ record ∈ inbox.landings,
      CertifiedChain rules guest valid (startRecord genesisHeight startHash) record) ∧
    (∀ signal ∈ inbox.signals,
      CertifiedCheckpoint rules guest valid (startRecord genesisHeight startHash) signal) := by
  induction reachable with
  | start started =>
    obtain ⟨-, records, signals⟩ := start_storage started
    rw [records, signals]
    refine ⟨fun record listed ↦ ?_, fun _ listed ↦ absurd listed List.not_mem_nil⟩
    rw [List.mem_singleton.mp listed]
    exact .root
  | step _ step ih =>
    obtain ⟨records, signals⟩ := ih
    rcases step_cases step with ⟨env, input, leaves, proof, accepted⟩ | ⟨-, same, sameSignals⟩
    · obtain ⟨generation, _, origin, _, -, -, originAt, -, checks, rfl⟩ := land_spec.mp accepted
      obtain ⟨-, -, -, -, -, -, -, -, -, -, -, -, -, -, -, -, -, verified, -, -⟩ := checks
      have chained := records origin (List.mem_of_find?_eq_some originAt)
      have certified := sound _ _ verified
      refine ⟨fun record listed ↦ ?_, fun signal listed ↦ ?_⟩
      · rcases List.mem_cons.mp listed with rfl | old
        · exact CertifiedChain.landed (st := statement rules env generation input origin leaves)
            chained certified
        · exact records record old
      · rcases List.mem_cons.mp listed with rfl | old
        · exact ⟨_, chained, certified, rfl⟩
        · exact signals signal old
    · rw [same, sameSignals]
      exact ⟨records, signals⟩

/-- Every SignalService checkpoint a reachable Inbox saved is at or below c. -/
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

/-- Checkpoints only grow. From every reachable Inbox state, each modeled call keeps or raises c,
leaves the slot 285 record at every height at or below c as it was (none is overwritten,
removed or added there), and keeps every SignalService checkpoint the Inbox saved readable with
the same height, hash and state root. The modeled calls include no rollback: the spec's single
exception, the settlement rollback a DAO upgrade executes after verifier failure (RECOV-8-27),
is outside them. -/
theorem checkpoints_only_grow {rules : LandRules} {genesisHeight startHash : Nat}
    {inbox next : Inbox} (reachable : Reachable rules genesisHeight startHash inbox)
    (step : Step rules inbox next) :
    inbox.checkpoint ≤ next.checkpoint ∧
    (∀ height ≤ inbox.checkpoint, next.landingAt height = inbox.landingAt height) ∧
    (∀ height signal, inbox.signalAt height = some signal → next.signalAt height = some signal) := by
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

private theorem run_reachable {rules : LandRules} {config : L2Config}
    {beacon : Nat → Option Hash} {genesisHeight startHash : Nat} {inbox : Inbox}
    {calls : List ((Nat → Option Hash) × Bridge.Call)}
    (run : Run rules config beacon genesisHeight startHash inbox calls) :
    Reachable rules genesisHeight startHash inbox := by
  induction run with
  | start reachable => exact reachable
  | inboxCall _ step ih => exact .step ih step
  | bridgeCall _ _ ih => exact ih

/-- An overlapping `land` appends just the suffix above actual c. The guest's cut binds c's
EL and Comet hashes and FI cursor. The suffix starts at that cursor, consumes exactly the
remaining interval up to the new head, and leaves the new checkpoint readable by Bridge. -/
theorem overlap_settles_suffix {rules : LandRules} {guest : GuestRules}
    {valid : ExecutionValid} {forcedInput : Statement → LandingSegment.SegmentBlock → Forced.Block}
    {config : L2Config} {beacon : Nat → Option Hash} {genesisHeight startHash : Nat}
    {inbox next : Inbox} {calls : List ((Nat → Option Hash) × Bridge.Call)}
    {env : L1Env} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    {generation : Nat} {tip : Checkpoint}
    (sound : VerifierSound rules guest valid) (checksFI : ExecutionChecksFI guest valid forcedInput)
    (run : Run rules config beacon genesisHeight startHash inbox calls)
    (widths : GuestCutWidths rules valid) (gen : inbox.generation = some generation)
    (atTip : inbox.landingAt inbox.checkpoint = some tip)
    (pBelow : input.parentHeight < inbox.checkpoint)
    (binding : LandingCutBinding rules generation input inbox.checkpoint leaves tip)
    (accepted : land rules env inbox input leaves proof = some next) :
    let count := inbox.checkpoint - input.parentHeight
    ∃ (record : Checkpoint) (origin : PerBlockCommittee.GenerationOrigin) (keys : List Hash)
      (segment : LandingSegment.Segment) (cursors : List Nat),
      inbox.landingAt input.parentHeight = some record ∧
      let st := statement rules env generation input record leaves
      guest.openOrigin st.referenceHash st.generation = some origin ∧
      CertifiesSegment rules guest valid origin st keys segment cursors ∧
      (∃ cut : LandingSegment.SegmentBlock,
        segment.blocks[count - 1]? = some cut ∧ cut.header.height = inbox.checkpoint ∧
        cut.elHash = tip.elHash ∧ cut.cometHash = tip.cometHash ∧
        cursors[count - 1]? = some inbox.fiHead) ∧
      (segment.blocks.drop count).length = input.lastHeight - inbox.checkpoint ∧
      ((segment.blocks.drop count).head?.map (·.header.lastBlockHash)) = some (some tip.cometHash) ∧
      Forced.run origin inbox.fiHead ((segment.blocks.map (forcedInput st)).drop count) =
        some (cursors.drop count) ∧
      Forced.consumed inbox.fiHead ((segment.blocks.map (forcedInput st)).drop count)
        (cursors.drop count) = List.range' inbox.fiHead (next.fiHead - inbox.fiHead) ∧
      next.checkpoint = input.lastHeight ∧ next.fiHead = input.forcedInclusionHead ∧
      next.landings = landedRecord st inbox.checkpoint :: inbox.landings ∧
      (∀ height ≤ inbox.checkpoint, next.landingAt height = inbox.landingAt height) ∧
      (∀ height signal, inbox.signalAt height = some signal → next.signalAt height = some signal) ∧
      stateRoot config beacon (checkpointStore next) input.lastHeight = some input.lastStateRoot ∧
      Run rules config beacon genesisHeight startHash next calls := by
  obtain ⟨g, _, record, current, hGen, _, atOrigin, atCurrent, checks, nextState⟩ :=
    land_spec.mp accepted
  have sameGen : g = generation := Option.some.inj (hGen.symm.trans gen)
  subst g
  have sameTip : current = tip := Option.some.inj (atCurrent.symm.trans atTip)
  subst current
  obtain ⟨-, -, cBelow, heightBound, -, -, -, leafCount, tipCursor, checkCut, -, -, -, -, -, -, -,
    verified, rootNonzero, -⟩ := checks
  have actualLeaf := checkCut.resolve_left (by omega)
  let st := statement rules env generation input record leaves
  obtain ⟨origin, opened, certified⟩ := sound st proof verified
  obtain ⟨keys, segment, cursors, certifiedSegment⟩ := certified
  have ⟨segOK, start, _, cursorsLen, terminalCursor, cutHash, executed⟩ := certifiedSegment
  let count := inbox.checkpoint - input.parentHeight
  let index := count - 1
  have countEq : count = index + 1 := by dsimp [index, count]; omega
  have leafInRange : index < leaves.length := by dsimp [index, count]; omega
  have validLeaves : ∀ leaf ∈ interiorLeaves rules segment cursors, leaf < limit256 := by
    intro leaf member
    obtain ⟨_, _, rfl⟩ := List.mem_map.mp member
    exact widths.1 _ _ _ _
  have leavesEq : leaves = interiorLeaves rules segment cursors := binding.1 _ validLeaves cutHash
  have inZip : index < (segment.blocks.zip cursors).dropLast.length := by
    simpa only [leavesEq, interiorLeaves, List.length_map] using leafInRange
  have nextWithin : index + 1 < segment.blocks.length := by
    rw [List.length_dropLast, List.length_zip, cursorsLen, Nat.min_self] at inZip
    omega
  have segmentLength : segment.blocks.length = input.lastHeight - input.parentHeight := by
    have lengths := congrArg List.length leavesEq
    simp only [interiorLeaves, List.length_map, List.length_dropLast, List.length_zip,
      cursorsLen, Nat.min_self] at lengths
    omega
  have suffixLength : (segment.blocks.drop count).length = input.lastHeight - inbox.checkpoint := by
    rw [List.length_drop, segmentLength]
    dsimp [count]
    omega
  have blockWithin : index < segment.blocks.length := by omega
  have cursorWithin : index < cursors.length := by omega
  have startHeight : segment.checkpoint.height = input.parentHeight :=
    congrArg PerBlockGuest.ProofCheckpoint.height start
  have atBlock := LandingSegment.accepted_segment_block_at segOK blockWithin
  have heightAtCut : segment.blocks[index].header.height = inbox.checkpoint := by
    rw [atBlock.1, startHeight]
    dsimp [index, count]
    omega
  have openedLeaf : (interiorLeaves rules segment cursors)[index]? =
      some (rules.cutLeaf inbox.checkpoint segment.blocks[index].elHash
        segment.blocks[index].cometHash cursors[index]) := by
    rw [List.getElem?_eq_getElem (by simpa only [interiorLeaves, List.length_map] using inZip)]
    simp only [interiorLeaves, List.getElem_map, List.getElem_dropLast, List.getElem_zip,
      heightAtCut]
  have leafEq : rules.cutLeaf inbox.checkpoint tip.elHash tip.cometHash tip.cursor =
      rules.cutLeaf inbox.checkpoint segment.blocks[index].elHash segment.blocks[index].cometHash
        cursors[index] := by
    rw [← leavesEq] at openedLeaf
    exact Option.some.inj (actualLeaf.symm.trans openedLeaf)
  obtain ⟨blockWidths, cursorWidths⟩ := widths.2 st segment cursors executed
  obtain ⟨elFits, cometFits⟩ := blockWidths _ (List.getElem_mem blockWithin)
  obtain ⟨el, comet, cursor⟩ := binding.2 _ _ _ elFits cometFits
    (cursorWidths _ (List.getElem_mem cursorWithin)) leafEq
  have firstLinks : ((segment.blocks.drop count).head?.map (·.header.lastBlockHash)) =
      some (some tip.cometHash) := by
    rw [List.head?_eq_getElem?, List.getElem?_drop, Nat.add_zero, countEq,
      List.getElem?_eq_getElem nextWithin]
    simp only [Option.map_some, atBlock.2 nextWithin, comet]
  have cursorAtCut : (record.cursor :: cursors)[count]? = some inbox.fiHead := by
    rw [countEq, List.getElem?_cons_succ, List.getElem?_eq_getElem cursorWithin, cursor, tipCursor]
  have fiOK := checksFI st segment cursors origin opened executed
  have fiSuffix := Forced.run_drop fiOK cursorAtCut
  have suffixLast : (cursors.drop count).getLast? = some input.forcedInclusionHead := by
    rw [List.getLast?_eq_getElem?, List.length_drop, List.getElem?_drop]
    have lastIndex : count + (cursors.length - count - 1) = cursors.length - 1 := by omega
    rw [lastIndex, ← List.getLast?_eq_getElem?]
    exact terminalCursor
  have settles := Forced.run_consumes_in_order fiSuffix
  simp only [List.getLastD_eq_getLast?, suffixLast, Option.getD_some] at settles
  have step : Step rules inbox next := .landed accepted
  obtain ⟨_, priorLandings, priorSignals⟩ := checkpoints_only_grow (run_reachable run) step
  have readable : stateRoot config beacon (checkpointStore next) input.lastHeight =
      some input.lastStateRoot := by
    rw [nextState]
    simp [stateRoot, checkpointStateRoot, checkpointStore, heightBound, rootNonzero]
  have resulting := Run.inboxCall run step
  refine ⟨record, origin, keys, segment, cursors, atOrigin, opened, certifiedSegment, ?_,
    suffixLength, firstLinks, fiSuffix, ?_, ?_, ?_, ?_, priorLandings, priorSignals, readable,
    resulting⟩
  · exact ⟨segment.blocks[index], List.getElem?_eq_getElem blockWithin, heightAtCut, el, comet,
      by rw [List.getElem?_eq_getElem cursorWithin, cursor, tipCursor]⟩
  · simpa only [nextState] using settles
  · rw [nextState]
  · rw [nextState]
  · rw [nextState]
    rfl

/-- Each Bridge call of a run read the checkpoint store of an earlier Inbox state, every
checkpoint of which the Inbox still holds with the same values. -/
private theorem run_roots {rules : LandRules} {config : L2Config} {beacon : Nat → Option Hash}
    {genesisHeight startHash : Nat} {inbox : Inbox}
    {calls : List ((Nat → Option Hash) × Bridge.Call)}
    (run : Run rules config beacon genesisHeight startHash inbox calls) :
    ∀ entry ∈ calls, ∃ earlier : Inbox,
      entry.1 = stateRoot config beacon (checkpointStore earlier) ∧
      ∀ height signal, earlier.signalAt height = some signal →
        inbox.signalAt height = some signal := by
  induction run with
  | start _ => exact fun _ listed ↦ absurd listed List.not_mem_nil
  | inboxCall before step ih =>
    intro entry listed
    obtain ⟨earlier, resolved, kept⟩ := ih entry listed
    exact ⟨earlier, resolved, fun height signal saved ↦
      (checkpoints_only_grow (run_reachable before) step).2.2 height signal
        (kept height signal saved)⟩
  | @bridgeCall inbox _ call _ ih =>
    intro entry listed
    rcases List.mem_append.mp listed with old | new
    · exact ih entry old
    · rw [List.mem_singleton.mp new]
      exact ⟨inbox, rfl, fun _ _ saved ↦ saved⟩

/-- A root the L1 store answers is the state root of a checkpoint the Inbox saved there. -/
private theorem store_root {inbox : Inbox} {blockId : Nat} {root : Hash}
    (read : checkpointStateRoot (checkpointStore inbox) blockId = some root) :
    ∃ signal, inbox.signalAt blockId = some signal ∧ signal.stateRoot = root := by
  unfold checkpointStateRoot at read
  split at read
  next =>
    simp only [checkpointStore, List.find?_map, Option.map_map] at read
    obtain ⟨found, filtered⟩ := Option.filter_eq_some_iff.mp read
    obtain ⟨signal, atId, rfl⟩ := Option.map_eq_some_iff.mp found
    exact ⟨signal, by simpa [Inbox.signalAt, Function.comp_def] using atId, rfl⟩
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

/-- Bridge funds. Run the Inbox and the L1 Bridge together, the Bridge reading the SignalService
that holds exactly the checkpoints the Inbox saved, with `usesBeaconRoots` false as on L1
(START-10-5). Each message that was NEW when the run began and that the Bridge leaves
RETRIABLE or DONE was processed by a call whose proof names a checkpoint the Inbox still holds
and whose Merkle proof checks against that checkpoint's state root. That checkpoint is certified
as in `reachable_checkpoints_certified`: a certified landing at the end of a chain from the start
write's record saved it.

The premises are `VerifierSound`, the start write the run begins with and the L1 flag; none is
about consensus, so this holds whatever the committee or the fallback key set signs. The
Bridge part is `Bridge.consumed_message_was_verified`. -/
theorem consumed_message_proven_against_certified_checkpoint {rules : LandRules}
    {guest : GuestRules} {valid : ExecutionValid} {config : L2Config}
    {beacon : Nat → Option Hash} {genesisHeight startHash : Nat} {inbox : Inbox}
    {calls : List ((Nat → Option Hash) × Bridge.Call)} {adapters : Bridge.Adapters}
    {s : Bridge.Contracts} {message : Hash}
    (sound : VerifierSound rules guest valid) (l1 : config.usesBeaconRoots = false)
    (run : Run rules config beacon genesisHeight startHash inbox calls)
    (fresh : s.status message = .new)
    (consumed : (Bridge.run adapters s calls).status message = .retriable ∨
      (Bridge.run adapters s calls).status message = .done) :
    ∃ before resolveRoot hop invoked after signal,
      calls = before ++ (resolveRoot, Bridge.Call.processMessage message (some hop) invoked) ::
        after ∧
      inbox.signalAt hop.blockId = some signal ∧
      adapters.verifyMerkle signal.stateRoot (adapters.signalSlot message) hop.merkleProof =
        true ∧
      CertifiedCheckpoint rules guest valid (startRecord genesisHeight startHash) signal := by
  obtain ⟨before, resolveRoot, proof, invoked, after, split, -, verified⟩ :=
    Bridge.consumed_message_was_verified adapters s calls message fresh consumed
  obtain ⟨hop, rfl, resolved, merkle⟩ := verified_hop verified
  obtain ⟨earlier, isResolution, kept⟩ :=
    run_roots run _ (by rw [split]; exact List.mem_append_right _ List.mem_cons_self)
  simp only at isResolution
  rw [isResolution] at resolved
  have read : checkpointStateRoot (checkpointStore earlier) hop.blockId = some hop.rootHash := by
    simpa [stateRoot, l1] using resolved
  obtain ⟨signal, savedThen, root⟩ := store_root read
  have savedNow := kept _ _ savedThen
  refine ⟨before, resolveRoot, hop, invoked, after, signal, split, savedNow, by rw [root]; exact merkle,
    ?_⟩
  exact (reachable_checkpoints_certified sound (run_reachable run)).2 signal
    (List.mem_of_find?_eq_some savedNow)

end Etna.Design.Funds
