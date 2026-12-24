import EtnaModel.Settlement
import EtnaProofs.L2StakingProtocol
import EtnaProofs.Land
import EtnaProofs.LandingSegment
import EtnaProofs.PerBlockGuest

namespace Etna.Design.Settlement
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol Land Funds

/-! ### Slot 258 and the order of the records -/

/-- What every state of a history satisfies. Generation 0 starts at S. A record above a
generation's start belongs to that generation or a later one, and no record or slot 258 entry is of
a later generation than the current one. -/
private structure Ordered (genesisHeight : Nat) (inbox : Inbox) : Prop where
  start : ∃ origin, inbox.originAt 0 = some origin ∧ origin.height = genesisHeight
  current : ∃ generation, inbox.generation = some generation ∧
    (∀ entry ∈ inbox.origins, entry.1 ≤ generation) ∧
    ∀ record ∈ inbox.landings, record.generation ≤ generation
  bounded : ∀ record ∈ inbox.landings, record.height ≤ inbox.checkpoint
  above : ∀ record ∈ inbox.landings, ∀ generation origin,
    inbox.originAt generation = some origin → origin.height < record.height →
      generation ≤ record.generation

private theorem originAt_mem {inbox : Inbox} {generation : Nat} {origin : GenerationOrigin}
    (found : inbox.originAt generation = some origin) : (generation, origin) ∈ inbox.origins := by
  obtain ⟨entry, atGeneration, rfl⟩ := Option.map_eq_some_iff.mp found
  have same : entry.1 = generation := by simpa using List.find?_some atGeneration
  exact same ▸ List.mem_of_find?_eq_some atGeneration

/-- What a call other than `land` does to c, the records and slot 258: nothing, or a recovery
records the next generation at c. -/
private theorem called_cases {rules : LandRules} {inbox next : Inbox} (step : Step rules inbox next)
    (kept : next.landings = inbox.landings) :
    next.signals = inbox.signals ∧ next.checkpoint = inbox.checkpoint ∧
      ((next.generation = inbox.generation ∧ next.origins = inbox.origins) ∨
        ∃ generation origin, inbox.generation = some generation ∧
          next.generation = some (generation + 1) ∧
          next.origins = (generation + 1, origin) :: inbox.origins ∧
          origin.height = inbox.checkpoint) := by
  cases step with
  | landed accepted =>
    obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
    exact absurd (congrArg List.length kept) (by simp)
  | recover accepted =>
    unfold recover at accepted
    obtain ⟨generation, current, rest⟩ := Option.bind_eq_some_iff.mp accepted
    split at rest
    next =>
      obtain ⟨recorded, written, equal⟩ := Option.bind_eq_some_iff.mp rest
      cases Option.some.inj equal
      unfold recordOrigin at written
      split at written
      next =>
        cases Option.some.inj written
        exact ⟨rfl, rfl, Or.inr ⟨generation, _, current, rfl, rfl, rfl⟩⟩
      next => contradiction
    next => contradiction
  | setMinTotalStake _ | setFallbackKeys _ => exact ⟨rfl, rfl, Or.inl ⟨rfl, rfl⟩⟩
  | invalidateRecoveryNonce accepted =>
    unfold invalidateRecoveryNonce at accepted
    split at accepted
    · cases Option.some.inj accepted
      exact ⟨rfl, rfl, Or.inl ⟨rfl, rfl⟩⟩
    · contradiction

private theorem originAt_cons {inbox next : Inbox} {generation other : Nat}
    {origin : GenerationOrigin} (written : next.origins = (generation, origin) :: inbox.origins) :
    next.originAt other = if other = generation then some origin else inbox.originAt other := by
  unfold Inbox.originAt
  rw [written, List.find?_cons]
  by_cases same : other = generation
  · simp [same]
  · have distinct : (generation == other) = false := by simpa using Ne.symm same
    simp [same, distinct]

/-- Slot 258 is written once per generation (RECOV-8.4-3): a later call keeps every entry. -/
private theorem called_keeps_origins {rules : LandRules} {genesisHeight : Nat} {inbox next : Inbox}
    (ordered : Ordered genesisHeight inbox) (step : Step rules inbox next)
    (kept : next.landings = inbox.landings) {generation : Nat} {origin : GenerationOrigin}
    (found : inbox.originAt generation = some origin) :
    next.originAt generation = some origin := by
  obtain ⟨-, -, ⟨-, same⟩ | ⟨current, _, isCurrent, -, written, -⟩⟩ := called_cases step kept
  · rw [Inbox.originAt, same]
    exact found
  · obtain ⟨g, isG, origins, -⟩ := ordered.current
    have below := origins _ (originAt_mem found)
    have : current = g := Option.some.inj (isCurrent.symm.trans isG)
    rw [originAt_cons written, ite_eq_right (by dsimp only at below; omega)]
    exact found

private theorem start_state {owner : Nat} {settings : FallbackSettings} {timing : GenerationTiming}
    {schedule : RulesSchedule} {nonce genesisHeight l1Block timestamp startHash : Nat}
    {inbox : Inbox}
    (started : start { owner, settings, timing, schedule, recoveryNonce := nonce }
      genesisHeight l1Block timestamp startHash = some inbox) :
    Ordered genesisHeight inbox ∧ inbox.checkpoint = genesisHeight ∧
      inbox.landings = [startRecord genesisHeight startHash] ∧ inbox.signals = [] := by
  unfold start at started
  split at started
  next =>
    obtain ⟨next, recorded, rfl⟩ := Option.map_eq_some_iff.mp started
    unfold recordOrigin at recorded
    split at recorded
    next =>
      cases Option.some.inj recorded
      refine ⟨⟨⟨⟨genesisHeight, l1Block, timestamp, settings.keysHash, timing⟩, rfl, rfl⟩,
        ⟨0, rfl, ?_, ?_⟩, ?_, ?_⟩, rfl, rfl, rfl⟩
      · intro entry listed
        rw [List.mem_singleton.mp listed]
        exact Nat.le_refl _
      · intro record listed
        rw [List.mem_singleton.mp listed]
        exact Nat.le_refl _
      · intro record listed
        rw [List.mem_singleton.mp listed]
        exact Nat.le_refl _
      · intro record _ generation origin found _
        have atZero := congrArg Prod.fst (List.mem_singleton.mp (originAt_mem found))
        dsimp only at atZero
        omega
    next => contradiction
  next => contradiction

private theorem called_ordered {rules : LandRules} {genesisHeight : Nat} {inbox next : Inbox}
    (ordered : Ordered genesisHeight inbox) (step : Step rules inbox next)
    (kept : next.landings = inbox.landings) : Ordered genesisHeight next := by
  obtain ⟨startOrigin, atStart, startHeight⟩ := ordered.start
  refine ⟨⟨startOrigin, called_keeps_origins ordered step kept atStart, startHeight⟩, ?_, ?_, ?_⟩
  all_goals
    obtain ⟨-, sameC, ⟨sameGeneration, sameOrigins⟩ | ⟨current, origin, isCurrent, isNext, written,
      atC⟩⟩ := called_cases step kept
  · rw [sameGeneration, sameOrigins, kept]
    exact ordered.current
  · obtain ⟨g, isG, origins, records⟩ := ordered.current
    have same : current = g := Option.some.inj (isCurrent.symm.trans isG)
    refine ⟨current + 1, isNext, fun entry listed ↦ ?_, fun record listed ↦ ?_⟩
    · rcases List.mem_cons.mp (written ▸ listed) with rfl | old
      · exact Nat.le_refl _
      · have := origins entry old
        omega
    · have := records record (kept ▸ listed)
      omega
  · rw [sameC, kept]
    exact ordered.bounded
  · rw [sameC, kept]
    exact ordered.bounded
  · intro record listed generation other found
    rw [Inbox.originAt, sameOrigins] at found
    exact ordered.above record (kept ▸ listed) generation other found
  · intro record listed generation other found higher
    rw [originAt_cons written] at found
    split at found
    · obtain rfl := Option.some.inj found
      have := ordered.bounded record (kept ▸ listed)
      omega
    · exact ordered.above record (kept ▸ listed) generation other found higher

private theorem landed_ordered {rules : LandRules} {genesisHeight : Nat} {env : L1Env}
    {inbox next : Inbox} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    (ordered : Ordered genesisHeight inbox)
    (accepted : land rules env inbox input leaves proof = some next) :
    Ordered genesisHeight next := by
  obtain ⟨g, _, _, _, isG, -, -, -, checks, rfl⟩ := land_spec.mp accepted
  obtain ⟨current, isCurrent, origins, records⟩ := ordered.current
  have same : g = current := Option.some.inj (isG.symm.trans isCurrent)
  have advanced : inbox.checkpoint < input.lastHeight := checks.2.2.1
  refine ⟨ordered.start, ⟨current, isCurrent, origins, fun record listed ↦ ?_⟩,
    fun record listed ↦ ?_, fun record listed generation origin found higher ↦ ?_⟩
  · rcases List.mem_cons.mp listed with rfl | old
    · exact Nat.le_of_eq same
    · exact records record old
  · rcases List.mem_cons.mp listed with rfl | old
    · exact Nat.le_refl _
    · exact Nat.le_trans (ordered.bounded record old) (Nat.le_of_lt advanced)
  · rcases List.mem_cons.mp listed with rfl | old
    · have := origins _ (originAt_mem found)
      dsimp only at this ⊢
      omega
    · exact ordered.above record old generation origin found higher

/-! ### Which landings lead to a record -/

private theorem consecutive_snoc : ∀ {run : List Segment} {next : Segment},
    consecutive run = true →
    (∀ last ∈ run.getLast?, terminalCheckpoint last = some next.checkpoint) →
    consecutive (run ++ [next]) = true
  | [], _, _, _ => rfl
  | [last], next, _, joins => by
    simp [consecutive, joins last rfl]
  | first :: second :: rest, next, chained, joins => by
    simp only [consecutive, Bool.and_eq_true, List.cons_append] at chained ⊢
    exact ⟨chained.1, consecutive_snoc (run := second :: rest) chained.2
      (fun last isLast ↦ joins last (by simpa using isLast))⟩

/-- Every record the Inbox holds above S, and every checkpoint a landing saved, comes with the
landings that lead to it. -/
private def AllLanded (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (genesisHeight startHash : Nat) (inbox : Inbox) : Prop :=
  (∀ record ∈ inbox.landings, record = startRecord genesisHeight startHash ∨
    ∃ signal ∈ inbox.signals, ∃ origin links,
      Lands rules guest valid inbox origin links record signal) ∧
  ∀ signal ∈ inbox.signals, ∃ record ∈ inbox.landings, ∃ origin links,
    Lands rules guest valid inbox origin links record signal

/-- A state that holds the same or more records and slot 258 entries keeps each `Lands`. -/
private theorem Lands.mono {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {inbox next : Inbox} {origin : GenerationOrigin} {links : List Link} {record : Checkpoint}
    {signal : Signal} (lands : Lands rules guest valid inbox origin links record signal)
    (origins : ∀ generation origin, inbox.originAt generation = some origin →
      next.originAt generation = some origin)
    (records : ∀ record ∈ inbox.landings, record ∈ next.landings) :
    Lands rules guest valid next origin links record signal := by
  obtain ⟨recorded, ⟨base, listed, first⟩, chained, certified, last⟩ := lands
  exact ⟨origins _ _ recorded, ⟨base, records _ listed, first⟩, chained, certified, last⟩

private theorem landed_all {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {genesisHeight startHash : Nat} {env : L1Env} {inbox next : Inbox} {input : LandInput}
    {leaves : List Hash} {proof : List UInt8} (ordered : Ordered genesisHeight inbox)
    (all : AllLanded rules guest valid genesisHeight startHash inbox)
    (accepted : land rules env inbox input leaves proof = some next)
    (sound : ∀ st, rules.verifyProof (rules.statementHash st) proof = true →
      CertifiedLanding rules guest valid st)
    (reads : ∀ generation origin, guest.openOrigin (env.blockHash input.l1ReferenceBlockNumber)
      generation = some origin → inbox.originAt generation = some origin) :
    AllLanded rules guest valid genesisHeight startHash next := by
  obtain ⟨g, startHeight, parent, _, isG, isStart, atParent, -, checks, rfl⟩ :=
    land_spec.mp accepted
  obtain ⟨fromStart, -, -, -, -, -, -, -, -, -, -, -, verified, -, -⟩ := checks
  obtain ⟨origin, opened, originKeys, segment, certifies⟩ := sound _ verified
  have recorded : inbox.originAt g = some origin := reads _ _ opened
  have height : startHeight = origin.height := by
    simp only [Inbox.generationStartHeight, isG, recorded, Option.bind_eq_bind, Option.bind_some,
      Option.map_some, Option.some.injEq] at isStart
    exact isStart.symm
  have parentListed := List.mem_of_find?_eq_some atParent
  have parentHeight : parent.height = input.parentHeight := by
    simpa using List.find?_some atParent
  have segmentStart : segment.checkpoint = ⟨parent.height, parent.elHash, parent.cometHash⟩ := by
    rw [certifies.2.1]
    simp [statement, parentHeight]
  let st := statement rules env g input parent leaves
  let link : Link := ⟨st, originKeys, segment⟩
  let record := landedRecord st inbox.checkpoint
  let signal := savedSignal st
  let after : Inbox := { inbox with
    checkpoint := input.lastHeight, checkpointHash := input.lastBlockHash,
    landings := record :: inbox.landings, signals := signal :: inbox.signals }
  have grows : ∀ entry ∈ inbox.landings, entry ∈ after.landings :=
    fun _ listed ↦ List.mem_cons_of_mem _ listed
  have fresh : ∃ origin links, Lands rules guest valid after origin links record signal := by
    rcases Nat.eq_or_lt_of_le fromStart with atStart | above
    · refine ⟨origin, [link], recorded, ⟨parent, grows _ parentListed, by omega, ?_⟩, rfl, ?_,
        link, rfl, rfl, rfl⟩
      · simp [link, segmentStart]
      · intro other listed
        obtain rfl := List.mem_singleton.mp listed
        exact ⟨rfl, certifies⟩
    · have sameGeneration : parent.generation = g := by
        obtain ⟨current, isCurrent, -, records⟩ := ordered.current
        have atMost := records _ parentListed
        have atLeast := ordered.above _ parentListed g origin recorded (by omega)
        have : g = current := Option.some.inj (isG.symm.trans isCurrent)
        omega
      rcases all.1 _ parentListed with isRoot | ⟨parentSignal, -, parentOrigin, links, lands⟩
      · obtain ⟨startOrigin, atZero, startsAt⟩ := ordered.start
        have zero : g = 0 := by rw [← sameGeneration, isRoot]; rfl
        have rootHeight : parent.height = genesisHeight := by rw [isRoot]; rfl
        rw [zero, atZero] at recorded
        obtain rfl := Option.some.inj recorded
        omega
      · obtain ⟨parentRecorded, ⟨base, baseListed, baseHeight, first⟩, chained, certified,
          final, isFinal, parentIs, -⟩ := lands
        have sameOrigin : parentOrigin = origin := by
          rw [sameGeneration, recorded] at parentRecorded
          exact (Option.some.inj parentRecorded).symm
        subst sameOrigin
        refine ⟨parentOrigin, links ++ [link], recorded, ⟨base, grows _ baseListed, baseHeight, ?_⟩,
          ?_, ?_, link, by simp, rfl, rfl⟩
        · cases links with
          | nil => simp at first
          | cons _ _ => simpa using first
        · rw [List.map_append]
          refine consecutive_snoc chained fun last isLast ↦ ?_
          rw [List.getLast?_map, isFinal] at isLast
          obtain rfl := Option.some.inj isLast
          have finalCertified := (certified final (List.mem_of_getLast? isFinal)).2
          rw [finalCertified.2.2.1]
          change _ = some segment.checkpoint
          rw [segmentStart, parentIs]
          rfl
        · intro other listed
          rcases List.mem_append.mp listed with old | new
          · exact ⟨(certified other old).1.trans sameGeneration, (certified other old).2⟩
          · obtain rfl := List.mem_singleton.mp new
            exact ⟨rfl, certifies⟩
  refine ⟨fun entry listed ↦ ?_, fun entry listed ↦ ?_⟩
  · rcases List.mem_cons.mp listed with rfl | old
    · exact Or.inr ⟨signal, List.mem_cons_self, fresh⟩
    · rcases all.1 entry old with isRoot | ⟨saved, inSignals, origin, links, lands⟩
      · exact Or.inl isRoot
      · exact Or.inr ⟨saved, List.mem_cons_of_mem _ inSignals, origin, links,
          lands.mono (fun _ _ ↦ id) grows⟩
  · rcases List.mem_cons.mp listed with rfl | old
    · exact ⟨record, List.mem_cons_self, fresh⟩
    · obtain ⟨entry, inLandings, origin, links, lands⟩ := all.2 _ old
      exact ⟨entry, grows _ inLandings, origin, links, lands.mono (fun _ _ ↦ id) grows⟩

/-! ### The set that signed it -/

/-- Guests that opened different key lists for one fallbackKeysHash accept the same segment. -/
private theorem acceptSegment_originKeys {guest : GuestRules} {chainId : String}
    {origin : GenerationOrigin} {keys others : List Hash} {members : List Member}
    {segment : Segment} (binds : FallbackHashBinds guest)
    (opened : fallback guest.boundary.committee origin.fallbackKeysHash keys = some members)
    (accepted : acceptSegment guest.boundary guest.verifyVote chainId origin others segment =
      true) :
    acceptSegment guest.boundary guest.verifyVote chainId origin keys segment = true := by
  obtain ⟨originLe, _, _, _, sets, boundary⟩ := accepted_segment_boundary accepted
  have same : boundarySets guest.boundary origin keys segment.checkpoint segment.openings =
      boundarySets guest.boundary origin others segment.checkpoint segment.openings := by
    rcases Nat.lt_or_ge (origin.height + 1) segment.checkpoint.height with late | early
    · unfold boundarySets
      simp only [show segment.checkpoint.height ≠ origin.height by omega,
        show segment.checkpoint.height ≠ origin.height + 1 by omega, ite_false]
    · have otherOpened : ∃ first, fallback guest.boundary.committee origin.fallbackKeysHash
          others = some first := by
        rcases Nat.eq_or_lt_of_le originLe with atOrigin | above
        · rw [boundary_origin _ _ _ _ _ atOrigin.symm] at boundary
          obtain ⟨initial, initialAt, -⟩ := Option.map_eq_some_iff.mp boundary
          exact ⟨initial, initialAt⟩
        · obtain ⟨_, _, _, -, -, -, -, firstAt, -⟩ := boundary_after_origin above boundary
          rw [ite_eq_left (by omega)] at firstAt
          exact ⟨_, firstAt⟩
      obtain ⟨first, firstAt⟩ := otherOpened
      have equal := opened.trans ((congrArg some (binds _ _ _ _ _ opened firstAt)).trans
        firstAt.symm)
      unfold boundarySets
      simp only [equal]
  have sameSet : segmentSet guest.boundary origin keys segment =
      segmentSet guest.boundary origin others segment := by
    funext height
    unfold segmentSet
    rw [same]
  unfold acceptSegment at accepted ⊢
  rw [sameSet]
  exact accepted

/-- The landings that lead to a record show that the committee signed it. -/
private theorem Lands.signed {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {inbox : Inbox} {origin : GenerationOrigin} {links : List Link} {record : Checkpoint}
    {signal : Signal} (setHashBinds : guest.boundary.SetHashBinds)
    (fallbackBinds : FallbackHashBinds guest) (opens : ExecutionOpensPostState guest valid)
    (lands : Lands rules guest valid inbox origin links record signal) :
    ∃ originKeys, SignedByCommittee guest origin originKeys (landedBlocks links) record := by
  obtain ⟨-, ⟨base, -, baseHeight, first⟩, chained, certified, final, isFinal, recordIs, -⟩ := lands
  match links, first, chained, certified, isFinal with
  | head :: rest, first, chained, certified, isFinal =>
    have headStart : head.segment.checkpoint.height = origin.height := by
      have atBase := congrArg ProofCheckpoint.height (Option.some.inj first)
      exact atBase.trans baseHeight
    have headAccepted := (certified head List.mem_cons_self).2.1
    rw [(certified head List.mem_cons_self).1] at headAccepted
    obtain ⟨-, _, _, _, sets, boundary⟩ := accepted_segment_boundary headAccepted
    rw [boundary_origin _ _ _ _ _ headStart] at boundary
    obtain ⟨initial, opened, -⟩ := Option.map_eq_some_iff.mp boundary
    have segments : ∀ segment ∈ head.segment :: rest.map Link.segment,
        ∃ link ∈ head :: rest, link.segment = segment := by
      intro segment listed
      rw [← List.map_cons] at listed
      exact List.mem_map.mp listed
    have accepted : ∀ segment ∈ head.segment :: rest.map Link.segment,
        acceptSegment guest.boundary guest.verifyVote (guest.chainId record.generation) origin
          head.originKeys segment = true := by
      intro segment listed
      obtain ⟨link, inLinks, rfl⟩ := segments segment listed
      have own := (certified link inLinks).2.1
      rw [(certified link inLinks).1] at own
      exact acceptSegment_originKeys fallbackBinds opened own
    have postStates : ∀ segment ∈ head.segment :: rest.map Link.segment,
        ∀ last ∈ segment.blocks.getLast?,
          guest.boundary.openParentDecision last.header.height last.elHash = some last.input := by
      intro segment listed last isLast
      obtain ⟨link, inLinks, rfl⟩ := segments segment listed
      exact opens _ _ (certified link inLinks).2.2.2.2.2 last isLast
    have covered := fun blk landed ↦ landed_run_covered (blk := blk) setHashBinds postStates
      headStart chained accepted landed
    have heights := fun index inRange ↦
      (landed_run_chain setHashBinds postStates headStart chained accepted index inRange).1
    refine ⟨head.originKeys, ?_, covered⟩
    obtain ⟨last, isLast, terminalIs⟩ := Option.map_eq_some_iff.mp
      (certified final (List.mem_of_getLast? isFinal)).2.2.2.1
    have blocksLast : (landedBlocks (head :: rest)).getLast? = some last := by
      obtain ⟨init, split⟩ := List.getLast?_eq_some_iff.mp isFinal
      rw [landedBlocks, split]
      simp [isLast]
    have terminalHeight := congrArg ProofCheckpoint.height terminalIs
    have terminalEl := congrArg ProofCheckpoint.elHash terminalIs
    have terminalComet := congrArg ProofCheckpoint.cometHash terminalIs
    have recordHeight : record.height = final.statement.terminal.height := by rw [recordIs]; rfl
    have recordEl : record.elHash = final.statement.terminal.elHash := by rw [recordIs]; rfl
    have recordComet : record.cometHash = final.statement.terminal.cometHash := by
      rw [recordIs]; rfl
    dsimp only at terminalHeight terminalEl terminalComet
    obtain ⟨-, signed, signedIn, members, commit, above, atSigned, -, has, enough, -, -⟩ :=
      covered last (List.mem_of_getLast? blocksLast)
    have signedLast : signed = last := by
      obtain ⟨index, inRange, rfl⟩ := List.mem_iff_getElem.mp signedIn
      have atEnd : ((head.segment :: rest.map Link.segment).flatMap Segment.blocks)[
          ((head.segment :: rest.map Link.segment).flatMap Segment.blocks).length - 1]? =
            some last := by
        rw [← List.getLast?_eq_getElem?]
        exact blocksLast
      rw [List.getElem?_eq_getElem (by omega)] at atEnd
      have endHeight := heights _ (show
        ((head.segment :: rest.map Link.segment).flatMap Segment.blocks).length - 1 < _ by omega)
      have ownHeight := heights index inRange
      rw [Option.some.inj atEnd] at endHeight
      have : index =
          ((head.segment :: rest.map Link.segment).flatMap Segment.blocks).length - 1 := by omega
      subst this
      exact Option.some.inj atEnd
    subst signedLast
    refine ⟨signed, members, commit, blocksLast, by omega, by rw [recordEl, terminalEl],
      by rw [recordComet, terminalComet], ?_, has, ?_⟩
    · rw [recordHeight, ← terminalHeight]
      exact atSigned
    · rw [recordHeight, ← terminalHeight, recordComet, ← terminalComet]
      exact enough

/-! ### Every state of a history -/

private theorem history_state {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {genesisHeight startHash : Nat} {states : List Inbox}
    (sound : VerifierSound rules guest valid)
    (history : History rules guest genesisHeight startHash states) :
    ∃ inbox past, states = inbox :: past ∧ Ordered genesisHeight inbox ∧
      AllLanded rules guest valid genesisHeight startHash inbox ∧
      ∀ earlier ∈ states, ∀ generation origin, earlier.originAt generation = some origin →
        inbox.originAt generation = some origin := by
  induction history with
  | @start _ _ _ _ _ _ _ inbox started =>
    obtain ⟨ordered, -, records, signals⟩ := start_state started
    refine ⟨inbox, [], rfl, ordered, ⟨fun record listed ↦ ?_, fun signal listed ↦ ?_⟩,
      fun earlier listed ↦ ?_⟩
    · rw [records] at listed
      exact Or.inl (List.mem_singleton.mp listed)
    · rw [signals] at listed
      exact absurd listed List.not_mem_nil
    · rw [List.mem_singleton.mp listed]
      exact fun _ _ ↦ id
  | @landed inbox next past env input _ _ _ accepted reads ih =>
    obtain ⟨_, _, same, ordered, all, kept⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    have sameOrigins : next.origins = inbox.origins := by
      obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
      rfl
    refine ⟨next, _, rfl, landed_ordered ordered accepted, landed_all ordered all accepted
      (fun st ↦ sound st _) (fun generation origin opened ↦ ?_),
      fun earlier listed generation origin found ↦ ?_⟩
    · obtain ⟨earlier, listed, found⟩ := reads generation origin opened
      exact kept earlier listed generation origin found
    · rcases List.mem_cons.mp listed with rfl | old
      · exact found
      · rw [Inbox.originAt, sameOrigins]
        exact kept earlier old generation origin found
  | @called inbox next past _ step sameRecords ih =>
    obtain ⟨_, _, same, ordered, all, kept⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    have sameSignals := (called_cases step sameRecords).1
    have origins := fun generation origin ↦
      called_keeps_origins (generation := generation) (origin := origin) ordered step sameRecords
    have records : ∀ record ∈ inbox.landings, record ∈ next.landings := fun _ listed ↦
      sameRecords ▸ listed
    refine ⟨next, _, rfl, called_ordered ordered step sameRecords,
      ⟨fun record listed ↦ ?_, fun signal listed ↦ ?_⟩,
      fun earlier listed generation origin found ↦ ?_⟩
    · rcases all.1 record (sameRecords ▸ listed) with isRoot |
        ⟨signal, inSignals, origin, links, lands⟩
      · exact Or.inl isRoot
      · exact Or.inr ⟨signal, sameSignals ▸ inSignals, origin, links, lands.mono origins records⟩
    · obtain ⟨record, inLandings, origin, links, lands⟩ := all.2 signal (sameSignals ▸ listed)
      exact ⟨record, records _ inLandings, origin, links, lands.mono origins records⟩
    · rcases List.mem_cons.mp listed with rfl | old
      · exact found
      · exact origins _ _ (kept earlier old generation origin found)

/-- Settlement. Every checkpoint that the Inbox holds above S, and every SignalService checkpoint
that a landing saved, was signed by the committee that 4.3 prescribes. A chain of certified
landings of its generation g leads to it from the record held at g's start height, which slot 258
gives. Its block carries a commit of more than two-thirds of the voting power of the set that
signs its height under g's chain_id, and each landed block since g's start is an ancestor of a
block with such a commit. The sets follow from g's fallback keys and the landed blocks' own
post-states alone, across landings and recoveries.

Premises: `VerifierSound`; `ExecutionOpensPostState`, which the execution proofs discharge; each
landing's reference block is on this L1 chain, in `History`; and two ideal hashes, `SetHashBinds`
and `FallbackHashBinds`. None is about honesty or stake. That the committee did not also sign a
conflicting block is `Accountability.conflicting_landings_implicate_third`. -/
theorem landed_checkpoints_signed {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {genesisHeight startHash : Nat} {inbox : Inbox} {past : List Inbox}
    (setHashBinds : guest.boundary.SetHashBinds) (fallbackBinds : FallbackHashBinds guest)
    (opens : ExecutionOpensPostState guest valid) (sound : VerifierSound rules guest valid)
    (history : History rules guest genesisHeight startHash (inbox :: past)) :
    (∀ record ∈ inbox.landings, record = startRecord genesisHeight startHash ∨
      ∃ signal ∈ inbox.signals, Settled rules guest valid inbox record signal) ∧
    ∀ signal ∈ inbox.signals, ∃ record ∈ inbox.landings,
      Settled rules guest valid inbox record signal := by
  obtain ⟨_, _, same, -, all, -⟩ := history_state sound history
  obtain ⟨rfl, rfl⟩ := List.cons.inj same
  refine ⟨fun record listed ↦ ?_, fun signal listed ↦ ?_⟩
  · rcases all.1 record listed with isRoot | ⟨signal, inSignals, origin, links, lands⟩
    · exact Or.inl isRoot
    · obtain ⟨originKeys, signed⟩ := lands.signed setHashBinds fallbackBinds opens
      exact Or.inr ⟨signal, inSignals, origin, originKeys, links, lands, signed⟩
  · obtain ⟨record, inLandings, origin, links, lands⟩ := all.2 signal listed
    obtain ⟨originKeys, signed⟩ := lands.signed setHashBinds fallbackBinds opens
    exact ⟨record, inLandings, origin, originKeys, links, lands, signed⟩

end Etna.Design.Settlement
