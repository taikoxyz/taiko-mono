import EtnaModel.Settlement
import EtnaProofs.L2StakingProtocol
import EtnaProofs.Funds
import EtnaProofs.Land
import EtnaProofs.LandingSegment
import EtnaProofs.PerBlockGuest

namespace Etna.Design.Settlement
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol Land Funds
  SignalService

/-! ### Slot 258 and the order of the records -/

/-- What every Inbox of a history satisfies, trusted or not. Generation 0 starts at S. A record
above a generation's start belongs to that generation or a later one, and no record or slot 258
entry is of a later generation than the current one. c has a record, and nothing is above it. -/
private structure Ordered (genesisHeight : Nat) (inbox : Inbox) : Prop where
  start : ∃ origin, inbox.originAt 0 = some origin ∧ origin.height = genesisHeight
  current : ∃ generation, inbox.generation = some generation ∧
    (∀ entry ∈ inbox.origins, entry.1 ≤ generation) ∧
    ∀ record ∈ inbox.landings, record.generation ≤ generation
  bounded : ∀ record ∈ inbox.landings, record.height ≤ inbox.checkpoint
  above : ∀ record ∈ inbox.landings, ∀ generation origin,
    inbox.originAt generation = some origin → origin.height < record.height →
      generation ≤ record.generation
  saved : ∀ signal ∈ inbox.signals, signal.height ≤ inbox.checkpoint
  tip : ∃ record, inbox.landingAt inbox.checkpoint = some record ∧
    record.elHash = inbox.checkpointHash
  fits : inbox.timing.fitsStorage = true ∧ inbox.checkpoint < limit48

private theorem originAt_mem {inbox : Inbox} {generation : Nat} {origin : GenerationOrigin}
    (found : inbox.originAt generation = some origin) : (generation, origin) ∈ inbox.origins := by
  obtain ⟨entry, atGeneration, rfl⟩ := Option.map_eq_some_iff.mp found
  have same : entry.1 = generation := by simpa using List.find?_some atGeneration
  exact same ▸ List.mem_of_find?_eq_some atGeneration

/-- A call is a `land`, or it keeps c, the records and the landing checkpoints. Then it keeps slot
258 too, or it is a recovery that records the next generation at c. -/
private theorem step_cases {rules : LandRules} {inbox next : Inbox} (step : Step rules inbox next) :
    (∃ env input leaves proof, land rules env inbox input leaves proof = some next) ∨
      (next.landings = inbox.landings ∧ next.signals = inbox.signals ∧
        next.checkpoint = inbox.checkpoint ∧ next.checkpointHash = inbox.checkpointHash ∧
        next.timing = inbox.timing ∧
        ((next.generation = inbox.generation ∧ next.origins = inbox.origins) ∨
          ∃ generation origin, inbox.generation = some generation ∧
            next.generation = some (generation + 1) ∧
            next.origins = (generation + 1, origin) :: inbox.origins ∧
            origin.height = inbox.checkpoint)) := by
  cases step with
  | landed accepted => exact Or.inl ⟨_, _, _, _, accepted⟩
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
        exact Or.inr ⟨rfl, rfl, rfl, rfl, rfl, Or.inr ⟨generation, _, current, rfl, rfl, rfl⟩⟩
      next => contradiction
    next => contradiction
  | setMinTotalStake _ | setFallbackKeys _ | scheduleRules _ | scheduleStop _ =>
    exact Or.inr ⟨rfl, rfl, rfl, rfl, rfl, Or.inl ⟨rfl, rfl⟩⟩
  | invalidateRecoveryNonce accepted =>
    unfold invalidateRecoveryNonce at accepted
    split at accepted
    · cases Option.some.inj accepted
      exact Or.inr ⟨rfl, rfl, rfl, rfl, rfl, Or.inl ⟨rfl, rfl⟩⟩
    · contradiction

private theorem called_cases {rules : LandRules} {inbox next : Inbox} (step : Step rules inbox next)
    (kept : next.landings = inbox.landings) :
    next.signals = inbox.signals ∧ next.checkpoint = inbox.checkpoint ∧
      next.checkpointHash = inbox.checkpointHash ∧ next.timing = inbox.timing ∧
      ((next.generation = inbox.generation ∧ next.origins = inbox.origins) ∨
        ∃ generation origin, inbox.generation = some generation ∧
          next.generation = some (generation + 1) ∧
          next.origins = (generation + 1, origin) :: inbox.origins ∧
          origin.height = inbox.checkpoint) := by
  rcases step_cases step with ⟨_, _, _, _, accepted⟩ | ⟨-, change⟩
  · obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
    exact absurd (congrArg List.length kept) (by simp)
  · exact change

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
  obtain ⟨-, -, -, -, ⟨-, same⟩ | ⟨current, _, isCurrent, -, written, -⟩⟩ := called_cases step kept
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
    Ordered genesisHeight inbox ∧
      inbox.landings = [startRecord genesisHeight startHash] ∧ inbox.signals = [] := by
  unfold start at started
  split at started
  next =>
    obtain ⟨next, recorded, rfl⟩ := Option.map_eq_some_iff.mp started
    unfold recordOrigin at recorded
    split at recorded
    next fits =>
      cases Option.some.inj recorded
      simp only [Bool.and_eq_true, decide_eq_true_eq] at fits
      refine ⟨⟨⟨⟨genesisHeight, l1Block, timestamp, settings.keysHash, timing⟩, rfl, rfl⟩,
        ⟨0, rfl, ?_, ?_⟩, ?_, ?_, fun _ listed ↦ absurd listed List.not_mem_nil,
        ⟨startRecord genesisHeight startHash, by simp [Inbox.landingAt, startRecord], rfl⟩,
        fits.1.2, fits.2.1⟩, rfl, rfl⟩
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
  obtain ⟨sameSignals, sameC, sameHash, sameTiming, change⟩ := called_cases step kept
  refine ⟨⟨startOrigin, called_keeps_origins ordered step kept atStart, startHeight⟩, ?_, ?_, ?_,
    by rw [sameSignals, sameC]; exact ordered.saved,
    by rw [Inbox.landingAt, kept, sameC, sameHash]; exact ordered.tip,
    by rw [sameTiming, sameC]; exact ordered.fits⟩
  all_goals
    obtain ⟨sameGeneration, sameOrigins⟩ | ⟨current, origin, isCurrent, isNext, written, atC⟩ :=
      change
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
    fun record listed ↦ ?_, fun record listed generation origin found higher ↦ ?_,
    fun signal listed ↦ ?_,
    ⟨⟨input.lastHeight, input.lastBlockHash, input.lastCometHash, g, inbox.checkpoint⟩,
      by simp [Inbox.landingAt], rfl⟩, ordered.fits.1, checks.2.2.2.1⟩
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
  · rcases List.mem_cons.mp listed with rfl | old
    · exact Nat.le_refl _
    · exact Nat.le_trans (ordered.saved signal old) (Nat.le_of_lt advanced)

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

private theorem AllLanded.mono {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {genesisHeight startHash : Nat} {inbox next : Inbox}
    (all : AllLanded rules guest valid genesisHeight startHash inbox)
    (origins : ∀ generation origin, inbox.originAt generation = some origin →
      next.originAt generation = some origin)
    (sameRecords : next.landings = inbox.landings) (sameSignals : next.signals = inbox.signals) :
    AllLanded rules guest valid genesisHeight startHash next := by
  have keeps := fun {origin links record signal}
      (lands : Lands rules guest valid inbox origin links record signal) ↦
    lands.mono origins fun _ listed ↦ sameRecords ▸ listed
  unfold AllLanded
  rw [sameRecords, sameSignals]
  refine ⟨fun record listed ↦ (all.1 record listed).imp_right ?_, fun signal listed ↦ ?_⟩
  · rintro ⟨signal, inSignals, origin, links, lands⟩
    exact ⟨signal, inSignals, origin, links, keeps lands⟩
  · obtain ⟨record, inLandings, origin, links, lands⟩ := all.2 signal listed
    exact ⟨record, inLandings, origin, links, keeps lands⟩

private theorem landed_all {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {genesisHeight startHash : Nat} {env : L1Env} {inbox next : Inbox} {input : LandInput}
    {leaves : List Hash} {proof : List UInt8} (ordered : Ordered genesisHeight inbox)
    (all : AllLanded rules guest valid genesisHeight startHash inbox)
    {verifyProof : Hash → List UInt8 → Bool}
    (accepted : land { rules with verifyProof } env inbox input leaves proof = some next)
    (certified : LandsCertified rules guest valid env inbox input leaves)
    (reads : ∀ generation origin, guest.openOrigin (env.blockHash input.l1ReferenceBlockNumber)
      generation = some origin → inbox.originAt generation = some origin) :
    AllLanded rules guest valid genesisHeight startHash next := by
  obtain ⟨g, startHeight, parent, _, isG, isStart, atParent, -, checks, rfl⟩ :=
    land_spec.mp accepted
  obtain ⟨origin, opened, originKeys, segment, certifies⟩ := certified _ _ isG atParent
  have fromStart := checks.1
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

/-- Guests that opened one fallback key set for a fallbackKeysHash read the same sets in a
segment. -/
private theorem segmentSet_originKeys {guest : GuestRules} {chainId : String}
    {origin : GenerationOrigin} {keys others : List Hash} {members : List Member}
    {segment : Segment}
    (opened : fallback guest.boundary.committee origin.fallbackKeysHash keys = some members)
    (binds : ∀ otherMembers, fallback guest.boundary.committee origin.fallbackKeysHash others =
      some otherMembers → members = otherMembers)
    (accepted : acceptSegment guest.boundary guest.verifyVote chainId origin others segment =
      true) :
    segmentSet guest.boundary origin keys segment =
      segmentSet guest.boundary origin others segment := by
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
      have equal := opened.trans ((congrArg some (binds _ firstAt)).trans firstAt.symm)
      unfold boundarySets
      simp only [equal]
  funext height
  unfold segmentSet
  rw [same]

/-- The landings that lead to a record show that the committee signed it, if no two sets that they
read collide. -/
private theorem Lands.signed {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {inbox : Inbox} {origin : GenerationOrigin} {links : List Link} {record : Checkpoint}
    {signal : Signal} (opens : ExecutionOpensPostState guest valid)
    (lands : Lands rules guest valid inbox origin links record signal)
    (binds : HashesBind guest origin links) :
    ∃ originKeys, SignedByCommittee guest origin originKeys (landedBlocks links) record := by
  obtain ⟨-, ⟨base, -, baseHeight, first⟩, chained, certified, final, isFinal, recordIs, -⟩ := lands
  match links, first, chained, certified, isFinal, binds with
  | head :: rest, first, chained, certified, isFinal, binds =>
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
    have sameSets : ∀ link ∈ head :: rest,
        segmentSet guest.boundary origin head.originKeys link.segment =
          segmentSet guest.boundary origin link.originKeys link.segment := fun link inLinks ↦
      segmentSet_originKeys opened (fun _ ↦ binds.fallbackKeys head List.mem_cons_self link inLinks
        _ _ opened) (certified link inLinks).2.1
    have accepted : ∀ segment ∈ head.segment :: rest.map Link.segment,
        acceptSegment guest.boundary guest.verifyVote (guest.chainId record.generation) origin
          head.originKeys segment = true := by
      intro segment listed
      obtain ⟨link, inLinks, rfl⟩ := segments segment listed
      have own := (certified link inLinks).2.1
      rw [(certified link inLinks).1] at own
      unfold acceptSegment at own ⊢
      rw [sameSets link inLinks]
      exact own
    have read : ∀ {members}, setsRead guest.boundary origin head.originKeys
        (head.segment :: rest.map Link.segment) members →
        ∃ link ∈ head :: rest,
          setsRead guest.boundary origin link.originKeys [link.segment] members := by
      intro members ⟨segment, listed, reads⟩
      obtain ⟨link, inLinks, rfl⟩ := segments segment listed
      rw [sameSets link inLinks] at reads
      exact ⟨link, inLinks, _, List.mem_cons_self, reads⟩
    have setHashBinds : guest.boundary.SetHashBinds (setsRead guest.boundary origin head.originKeys
        (head.segment :: rest.map Link.segment)) :=
      fun _ _ reads otherReads ↦ binds.validatorSets _ _ (read reads) (read otherReads)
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

/-! ### The rollback -/

/-- `inbox` holds everything `trusted` held, below what landings added since. -/
private structure Extends (trusted inbox : Inbox) : Prop where
  landings : ∃ newer, inbox.landings = newer ++ trusted.landings ∧
    ∀ record ∈ newer, trusted.checkpoint < record.height
  signals : ∃ newer, inbox.signals = newer ++ trusted.signals ∧
    ∀ signal ∈ newer, trusted.checkpoint < signal.height
  checkpoint : trusted.checkpoint ≤ inbox.checkpoint
  origins : ∀ generation origin, trusted.originAt generation = some origin →
    inbox.originAt generation = some origin

private theorem extends_landed {rules : LandRules} {env : L1Env} {trusted inbox next : Inbox}
    {input : LandInput} {leaves : List Hash} {proof : List UInt8} (grown : Extends trusted inbox)
    (accepted : land rules env inbox input leaves proof = some next) : Extends trusted next := by
  obtain ⟨_, _, _, _, -, -, -, -, checks, rfl⟩ := land_spec.mp accepted
  have advanced : inbox.checkpoint < input.lastHeight := checks.2.2.1
  have low := grown.checkpoint
  obtain ⟨records, sameRecords, recordsAbove⟩ := grown.landings
  obtain ⟨signals, sameSignals, signalsAbove⟩ := grown.signals
  refine ⟨⟨_ :: records, congrArg _ sameRecords, fun record listed ↦ ?_⟩,
    ⟨_ :: signals, congrArg _ sameSignals, fun signal listed ↦ ?_⟩, by dsimp only; omega,
    grown.origins⟩
  · rcases List.mem_cons.mp listed with rfl | old
    · exact Nat.lt_of_le_of_lt low advanced
    · exact recordsAbove record old
  · rcases List.mem_cons.mp listed with rfl | old
    · exact Nat.lt_of_le_of_lt low advanced
    · exact signalsAbove signal old

private theorem extends_called {rules : LandRules} {genesisHeight : Nat}
    {trusted inbox next : Inbox} (grown : Extends trusted inbox)
    (ordered : Ordered genesisHeight inbox) (step : Step rules inbox next)
    (kept : next.landings = inbox.landings) : Extends trusted next := by
  obtain ⟨sameSignals, sameC, -⟩ := called_cases step kept
  exact ⟨kept ▸ grown.landings, sameSignals ▸ grown.signals, sameC ▸ grown.checkpoint,
    fun generation origin found ↦
      called_keeps_origins ordered step kept (grown.origins generation origin found)⟩

private theorem filter_newer {α : Type} {newer older : List α} {height : α → Nat} {bound : Nat}
    (above : ∀ entry ∈ newer, bound < height entry) (below : ∀ entry ∈ older, height entry ≤ bound) :
    (newer ++ older).filter (fun entry ↦ height entry ≤ bound) = older := by
  rw [List.filter_append, List.filter_eq_nil_iff.mpr, List.nil_append, List.filter_eq_self]
  · exact fun entry listed ↦ decide_eq_true (below entry listed)
  · intro entry listed
    have := above entry listed
    simpa using this

private theorem rollback_exact {genesisHeight : Nat} {trusted inbox : Inbox}
    (ordered : Ordered genesisHeight trusted) (grown : Extends trusted inbox)
    (nonce : inbox.recoveryNonce + 1 < limit256) :
    rollback inbox trusted.checkpoint = some { inbox with
      checkpoint := trusted.checkpoint, checkpointHash := trusted.checkpointHash,
      landings := trusted.landings, signals := trusted.signals,
      recoveryNonce := inbox.recoveryNonce + 1 } := by
  obtain ⟨records, sameRecords, recordsAbove⟩ := grown.landings
  obtain ⟨signals, sameSignals, signalsAbove⟩ := grown.signals
  obtain ⟨tip, atTip, tipHash⟩ := ordered.tip
  have found : inbox.landingAt trusted.checkpoint = some tip := by
    rw [Inbox.landingAt, sameRecords, List.find?_append, List.find?_eq_none.mpr, Option.none_or]
    · exact atTip
    · intro record listed
      have := recordsAbove record listed
      simp only [beq_iff_eq]
      omega
  simp only [rollback, found, Option.bind_eq_bind, Option.bind_some, nonce, ite_true, sameRecords,
    sameSignals, tipHash, filter_newer (height := Checkpoint.height) recordsAbove ordered.bounded,
    filter_newer (height := Signal.height) signalsAbove ordered.saved]

/-! ### Every state of a history -/

/-- What `Proven` says before the committee's signatures are read off. -/
private def Backed (adapters : Bridge.Adapters) (atStart : List Saved) (inbox : Inbox)
    (message : Hash) : Prop :=
  Proven adapters atStart inbox (fun _ ↦ True) message

private theorem verified_backed {adapters : Bridge.Adapters} {atStart : List Saved}
    {inbox : Inbox} {message : Hash} {proof : Option HopProof}
    (verified : verifySignalReceived (l1StateRoot atStart inbox) adapters.verifyMerkle
      (adapters.signalSlot message) proof = .ok ()) : Backed adapters atStart inbox message := by
  obtain ⟨hop, -, ⟨root, held, merkle⟩ | ⟨signal, saved, merkle⟩⟩ :=
    verified_signal_checkpoint verified
  · exact Or.inl ⟨_, held, _, merkle⟩
  · exact Or.inr ⟨signal, List.mem_of_find?_eq_some saved, trivial, _, merkle⟩

/-- A call that leaves a message `RETRIABLE` or `DONE` found it backed, or verified it now. -/
private theorem call_backed {adapters : Bridge.Adapters} {atStart : List Saved} {inbox : Inbox}
    {s next : Bridge.Contracts} {call : Bridge.Call} {message : Hash}
    (accepted : Bridge.step adapters (l1StateRoot atStart inbox) s call = some next)
    (backed : s.status message = .retriable → Backed adapters atStart inbox message)
    (open_ : s.status message ≠ .done) (moved : next.status message ≠ .new) :
    Backed adapters atStart inbox message := by
  cases before : s.status message with
  | done => exact absurd before open_
  | retriable => exact backed before
  | new =>
    have ran : Bridge.run adapters s [(l1StateRoot atStart inbox, call)] = next := by
      simp [Bridge.run, accepted]
    have consumed : next.status message = .retriable ∨ next.status message = .done := by
      cases after : next.status message with
      | new => exact absurd after moved
      | retriable => exact Or.inl rfl
      | done => exact Or.inr rfl
    rw [← ran] at consumed
    obtain ⟨earlier, _, _, _, _, split, -, verified⟩ :=
      Bridge.consumed_message_was_verified adapters s _ message before consumed
    cases earlier with
    | nil =>
      obtain ⟨same, -⟩ := List.cons.inj split
      obtain ⟨rfl, -⟩ := Prod.mk.inj same
      exact verified_backed verified
    | cons _ _ => simp at split

/-- A call never takes a message out of `DONE`. -/
private theorem done_stays {adapters : Bridge.Adapters} {resolveRoot : Nat → Option Hash}
    {s next : Bridge.Contracts} {call : Bridge.Call} {message : Hash}
    (accepted : Bridge.step adapters resolveRoot s call = some next)
    (done : s.status message = .done) : next.status message = .done := by
  cases call with
  | processMessage other proof invoked =>
    simp only [Bridge.step] at accepted
    split at accepted
    next isNew =>
      split at accepted
      · cases Option.some.inj accepted
        have : message ≠ other := by rintro rfl; rw [done] at isNew; contradiction
        simp [Bridge.Contracts.setStatus, this, done]
      · contradiction
    next => contradiction
  | retryMessage other invoked =>
    simp only [Bridge.step] at accepted
    split at accepted
    next =>
      cases Option.some.inj accepted
      by_cases same : message = other <;> simp [Bridge.Contracts.setStatus, same, done]
    next => contradiction

/-- What holds of a state while every landing it holds is certified. A message that was `NEW` in
the first state of `states` and is `RETRIABLE` now is backed by a checkpoint still held. -/
private structure Trusted (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (adapters : Bridge.Adapters) (atStart : List Saved) (genesisHeight startHash : Nat)
    (states : List L1State) (l1 : L1State) : Prop where
  ordered : Ordered genesisHeight l1.inbox
  landed : AllLanded rules guest valid genesisHeight startHash l1.inbox
  backed : ∀ message, (∀ first ∈ states.getLast?, first.bridge.status message = .new) →
    l1.bridge.status message = .retriable → Backed adapters atStart l1.inbox message

private theorem history_state {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {adapters : Bridge.Adapters} {atStart : List Saved} {genesisHeight startHash : Nat}
    {trusted : Option L1State} {states : List L1State}
    (history : History rules guest valid adapters atStart genesisHeight startHash trusted states) :
    ∃ l1 past, states = l1 :: past ∧ Ordered genesisHeight l1.inbox ∧
      (∀ earlier ∈ states, ∀ generation origin,
        earlier.inbox.originAt generation = some origin →
          l1.inbox.originAt generation = some origin) ∧
      Trusted rules guest valid adapters atStart genesisHeight startHash states (trusted.getD l1) ∧
      ∀ last ∈ trusted, Extends last.inbox l1.inbox := by
  have grow : ∀ {past : List L1State} {l1 next : L1State},
      (∀ earlier ∈ l1 :: past, ∀ generation origin,
        earlier.inbox.originAt generation = some origin →
          l1.inbox.originAt generation = some origin) →
      (∀ generation origin, l1.inbox.originAt generation = some origin →
        next.inbox.originAt generation = some origin) →
      ∀ earlier ∈ next :: l1 :: past, ∀ generation origin,
        earlier.inbox.originAt generation = some origin →
          next.inbox.originAt generation = some origin := by
    intro past l1 next kept onward earlier listed generation origin found
    rcases List.mem_cons.mp listed with rfl | old
    · exact found
    · exact onward _ _ (kept earlier old generation origin found)
  induction history with
  | @start _ _ _ _ _ _ _ inbox bridge started =>
    obtain ⟨ordered, records, signals⟩ := start_state started
    refine ⟨_, [], rfl, ordered, ?_, ⟨ordered, ⟨fun record listed ↦ ?_, fun signal listed ↦ ?_⟩,
      fun message isNew retriable ↦ ?_⟩, fun _ listed ↦ absurd listed (by simp)⟩
    · intro earlier listed
      rw [List.mem_singleton.mp listed]
      exact fun _ _ ↦ id
    · rw [Option.getD_none, records] at listed
      exact Or.inl (List.mem_singleton.mp listed)
    · rw [Option.getD_none, signals] at listed
      exact absurd listed List.not_mem_nil
    · have fresh : bridge.status message = .new := isNew _ rfl
      exact absurd (fresh.symm.trans retriable) (by decide)
  | @landed l1 past inbox env input _ _ _ _ accepted certified reads ih =>
    obtain ⟨_, _, same, ordered, kept, good, -⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    have fields : inbox.origins = l1.inbox.origins ∧
        ∃ saved, inbox.signals = saved :: l1.inbox.signals := by
      obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
      exact ⟨rfl, _, rfl⟩
    have after := landed_ordered ordered accepted
    have onward : ∀ generation origin, l1.inbox.originAt generation = some origin →
        inbox.originAt generation = some origin := fun _ _ found ↦ by
      rw [Inbox.originAt, fields.1]
      exact found
    refine ⟨_, _, rfl, after, grow kept onward, ⟨after, landed_all ordered good.landed accepted
      certified fun generation origin opened ↦ ?_, fun message isNew retriable ↦ ?_⟩,
      fun _ listed ↦ absurd listed (by simp)⟩
    · obtain ⟨earlier, listed, found⟩ := reads generation origin opened
      exact kept earlier listed generation origin found
    · rcases good.backed message (by simpa using isNew) retriable with old |
        ⟨signal, listed, landed, merkle⟩
      · exact Or.inl old
      · obtain ⟨saved, sameSignals⟩ := fields.2
        exact Or.inr ⟨signal, sameSignals ▸ List.mem_cons_of_mem _ listed, landed, merkle⟩
  | @failed trusted l1 past inbox _ _ _ _ _ _ accepted ih =>
    obtain ⟨_, _, same, ordered, kept, good, extends_⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    have sameOrigins : inbox.origins = l1.inbox.origins := by
      obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
      rfl
    have grown : Extends (trusted.getD l1).inbox l1.inbox := by
      cases trusted with
      | none => exact ⟨⟨[], rfl, by simp⟩, ⟨[], rfl, by simp⟩, Nat.le_refl _, fun _ _ ↦ id⟩
      | some last => exact extends_ last rfl
    refine ⟨_, _, rfl, landed_ordered ordered accepted, grow kept fun _ _ found ↦ ?_,
      ⟨good.ordered, good.landed, fun message isNew ↦ good.backed message (by simpa using isNew)⟩,
      fun last isLast ↦ ?_⟩
    · rw [Inbox.originAt, sameOrigins]
      exact found
    · obtain rfl := Option.some.inj isLast
      exact extends_landed grown accepted
  | @called trusted l1 past inbox _ step sameRecords ih =>
    obtain ⟨_, _, same, ordered, kept, good, extends_⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    have after := called_ordered ordered step sameRecords
    have onward := fun generation origin ↦
      called_keeps_origins (generation := generation) (origin := origin) ordered step sameRecords
    refine ⟨_, _, rfl, after, grow kept onward, ?_,
      fun last isLast ↦ extends_called (extends_ last isLast) ordered step sameRecords⟩
    cases trusted with
    | some last =>
      exact ⟨good.ordered, good.landed, fun message isNew ↦
        good.backed message (by simpa using isNew)⟩
    | none =>
      have sameSignals := (called_cases step sameRecords).1
      refine ⟨after, ?_, fun message isNew retriable ↦ ?_⟩
      · exact good.landed.mono onward sameRecords sameSignals
      · have := good.backed message (by simpa using isNew) retriable
        unfold Backed Proven at this ⊢
        simp only [Option.getD_none] at this ⊢
        rw [sameSignals]
        exact this
  | @bridgeCalled trusted l1 past bridge call _ accepted ih =>
    obtain ⟨_, _, same, ordered, kept, good, extends_⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    refine ⟨_, _, rfl, ordered, grow kept fun _ _ ↦ id, ?_, extends_⟩
    cases trusted with
    | some last =>
      exact ⟨good.ordered, good.landed, fun message isNew ↦
        good.backed message (by simpa using isNew)⟩
    | none =>
      refine ⟨ordered, good.landed, fun message isNew retriable ↦ ?_⟩
      simp only [Option.getD_none] at retriable
      refine call_backed accepted (good.backed message (by simpa using isNew)) (fun done ↦ ?_)
        (by rw [retriable]; decide)
      rw [done_stays accepted done] at retriable
      contradiction
  | @rolledBack trusted l1 past inbox bridge _ restored revokes ih =>
    obtain ⟨_, _, same, ordered, kept, good, extends_⟩ := ih
    obtain ⟨rfl, rfl⟩ := List.cons.inj same
    simp only [Option.getD_some] at good
    have grown := extends_ trusted rfl
    have nonce : l1.inbox.recoveryNonce + 1 < limit256 := by
      obtain ⟨_, -, rest⟩ := Option.bind_eq_some_iff.mp restored
      split at rest
      next fits => exact fits
      next => contradiction
    rw [rollback_exact good.ordered grown nonce] at restored
    obtain rfl := Option.some.inj restored
    have onward : ∀ entry ∈ trusted.inbox.landings, entry ∈ l1.inbox.landings := by
      obtain ⟨_, sameRecords, -⟩ := grown.landings
      exact fun _ listed ↦ sameRecords ▸ List.mem_append_right _ listed
    have after : Ordered genesisHeight { l1.inbox with
        checkpoint := trusted.inbox.checkpoint, checkpointHash := trusted.inbox.checkpointHash,
        landings := trusted.inbox.landings, signals := trusted.inbox.signals,
        recoveryNonce := l1.inbox.recoveryNonce + 1 } := by
      obtain ⟨generation, isCurrent, origins, records⟩ := ordered.current
      exact ⟨ordered.start, ⟨generation, isCurrent, origins,
        fun record listed ↦ records record (onward record listed)⟩, good.ordered.bounded,
        fun record listed ↦ ordered.above record (onward record listed), good.ordered.saved,
        good.ordered.tip, ordered.fits.1, good.ordered.fits.2⟩
    refine ⟨_, _, rfl, after, grow kept fun _ _ ↦ id, ⟨after,
      good.landed.mono grown.origins rfl rfl, fun message isNew retriable ↦ ?_⟩,
      fun _ listed ↦ absurd listed (by simp)⟩
    rcases revokes message with ⟨-, isRevoked⟩ | ⟨unchanged, already⟩
    · simp only [Option.getD_none] at retriable
      rw [isRevoked] at retriable
      contradiction
    · simp only [Option.getD_none] at retriable
      exact good.backed message (by simpa using isNew) (already (unchanged ▸ retriable))

/-- A sound verifier certifies every landing that `land` accepts, so `History.landed` covers each
of them. -/
theorem accepted_landing_certified {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {env : L1Env} {inbox next : Inbox} {input : LandInput} {leaves : List Hash}
    {proof : List UInt8} {verifyProof : Hash → List UInt8 → Bool}
    (sound : VerifierSound { rules with verifyProof } guest valid)
    (accepted : land { rules with verifyProof } env inbox input leaves proof = some next) :
    LandsCertified rules guest valid env inbox input leaves := by
  intro generation parent isCurrent atParent
  obtain ⟨_, _, _, _, isCurrent', -, atParent', -, checks, -⟩ := land_spec.mp accepted
  obtain rfl := Option.some.inj (isCurrent'.symm.trans isCurrent)
  obtain rfl := Option.some.inj (atParent'.symm.trans atParent)
  obtain ⟨-, -, -, -, -, -, -, -, -, -, -, -, verified, -, -⟩ := checks
  exact sound _ _ verified

/-- Settlement. While every landing the Inbox holds is certified, every checkpoint that it holds
above S, and every SignalService checkpoint that a landing saved, was signed by the committee that
4.3 prescribes. A chain of certified landings of its generation g leads to it from the record held
at g's start height, which slot 258 gives. Its block carries a commit of more than two-thirds of
the voting power of the set that signs its height under g's chain_id, and each landed block since
g's start is an ancestor of a block with such a commit. The sets follow from g's fallback keys and
the landed blocks' own post-states alone, across landings, recoveries and rollbacks.

Premises: `VerifierSound`, for the landings `History` calls certified; `ExecutionOpensPostState`,
which the execution proofs discharge; each landing's reference block is on this L1 chain, in
`History`; and, inside `Settled`, that no two sets the landings leading to the record read collide
(`HashesBind`). None is about honesty or stake. That the committee did not also sign a conflicting block is
`Accountability.conflicting_landings_implicate_third`. -/
theorem landed_checkpoints_signed {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
    {adapters : Bridge.Adapters} {atStart : List Saved} {genesisHeight startHash : Nat}
    {l1 : L1State} {past : List L1State}
    (opens : ExecutionOpensPostState guest valid)
    (history : History rules guest valid adapters atStart genesisHeight startHash none
      (l1 :: past)) :
    (∀ record ∈ l1.inbox.landings, record = startRecord genesisHeight startHash ∨
      ∃ signal ∈ l1.inbox.signals, Settled rules guest valid l1.inbox record signal) ∧
    ∀ signal ∈ l1.inbox.signals, ∃ record ∈ l1.inbox.landings,
      Settled rules guest valid l1.inbox record signal := by
  obtain ⟨_, _, same, -, -, ⟨-, all, -⟩, -⟩ := history_state history
  obtain ⟨rfl, rfl⟩ := List.cons.inj same
  refine ⟨fun record listed ↦ ?_, fun signal listed ↦ ?_⟩
  · rcases all.1 record listed with isRoot | ⟨signal, inSignals, origin, links, lands⟩
    · exact Or.inl isRoot
    · exact Or.inr ⟨signal, inSignals, origin, links, lands, lands.signed opens⟩
  · obtain ⟨record, inLandings, origin, links, lands⟩ := all.2 signal listed
    exact ⟨record, inLandings, origin, links, lands, lands.signed opens⟩

/-- Bridge payments. While every landing the Inbox holds is certified, a call that completes a
message pays for a signal proven against a checkpoint the SignalService holds at that moment: one
from before the start, or one that a landing saved and the committee signed. A retry carries no
proof, yet a rollback leaves none that rests on a voided checkpoint (RECOV-8-27a). The message must
be `NEW` at the start write. A payment made after a bad landing and before the rollback is not
covered: it cannot be recovered (RECOV-8-35). The premises are those of
`landed_checkpoints_signed`. -/
theorem bridge_pays_for_signed_checkpoints {rules : LandRules} {guest : GuestRules}
    {valid : ExecutionValid} {adapters : Bridge.Adapters} {atStart : List Saved}
    {genesisHeight startHash : Nat} {l1 : L1State} {past : List L1State} {call : Bridge.Call}
    {next : Bridge.Contracts} {message : Hash}
    (opens : ExecutionOpensPostState guest valid)
    (history : History rules guest valid adapters atStart genesisHeight startHash none
      (l1 :: past))
    (fresh : ∀ first ∈ (l1 :: past).getLast?, first.bridge.status message = .new)
    (accepted : Bridge.step adapters (l1StateRoot atStart l1.inbox) l1.bridge call = some next)
    (unpaid : l1.bridge.status message ≠ .done) (paid : next.status message = .done) :
    Proven adapters atStart l1.inbox
      (fun signal ↦ ∃ record ∈ l1.inbox.landings, Settled rules guest valid l1.inbox record signal)
      message := by
  have signed := (landed_checkpoints_signed opens history).2
  obtain ⟨_, _, same, -, -, ⟨-, -, backed⟩, -⟩ := history_state history
  obtain ⟨rfl, rfl⟩ := List.cons.inj same
  rcases call_backed accepted (backed message fresh) unpaid (by rw [paid]; decide) with
    old | ⟨signal, listed, -, merkle⟩
  · exact Or.inl old
  · exact Or.inr ⟨signal, listed, signed signal listed, merkle⟩

/-- The rollback is exact (RECOV-8-27, RECOV-8-28, RECOV-8-31, RECOV-8-32). `trusted` is the
state before the first bad landing. After any calls since, however many landings the failed
verifier accepted, the rollback restores its checkpoint, records and landing checkpoints and
nothing else: no trusted one is lost and no later one stays. The generation, slot 258 and the
settings keep their current values, and the recovery nonce moves on. It fails only when the nonce
no longer fits. -/
theorem rollback_restores_trusted {rules : LandRules} {guest : GuestRules}
    {valid : ExecutionValid} {adapters : Bridge.Adapters} {atStart : List Saved}
    {genesisHeight startHash : Nat} {trusted l1 : L1State} {past : List L1State}
    (history : History rules guest valid adapters atStart genesisHeight startHash (some trusted)
      (l1 :: past)) (nonce : l1.inbox.recoveryNonce + 1 < limit256) :
    rollback l1.inbox trusted.inbox.checkpoint = some { l1.inbox with
      checkpoint := trusted.inbox.checkpoint, checkpointHash := trusted.inbox.checkpointHash,
      landings := trusted.inbox.landings, signals := trusted.inbox.signals,
      recoveryNonce := l1.inbox.recoveryNonce + 1 } := by
  obtain ⟨_, _, same, -, -, good, extends_⟩ := history_state history
  obtain ⟨rfl, rfl⟩ := List.cons.inj same
  exact rollback_exact good.ordered (extends_ trusted rfl) nonce

/-- The rollback consumes the nonce, so no recovery authorized before it can execute after it,
whatever calls come between (RECOV-8-31). -/
theorem rollback_voids_authorizations {rules : LandRules} {inbox next later : Inbox}
    {height caller l1Block timestamp : Nat} {authorization : RecoveryAuthorization}
    (rolled : rollback inbox height = some next) (steps : Steps rules next later)
    (issued : authorization.nonce ≤ inbox.recoveryNonce) :
    recover later caller l1Block timestamp authorization = none := by
  have advanced : next.recoveryNonce = inbox.recoveryNonce + 1 := by
    obtain ⟨_, -, rest⟩ := Option.bind_eq_some_iff.mp rolled
    split at rest
    · obtain rfl := Option.some.inj rest
      rfl
    · contradiction
  have onward := (same_nonce_same_generation steps).1
  cases result : recover later caller l1Block timestamp authorization with
  | none => rfl
  | some _ =>
    have := (recover_checks_current_state result).2.2.2.1
    omega

/-- When the current generation starts above c, as after a rollback past its recovery, no landing
succeeds in it, whatever calls come between (RECOV-8-33). -/
theorem no_landing_below_start {rules : LandRules} {inbox later : Inbox} {start : Nat}
    {env : L1Env} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
    (isStart : inbox.generationStartHeight = some start) (below : inbox.checkpoint < start)
    (steps : Steps rules inbox later) (sameGeneration : later.generation = inbox.generation) :
    land rules env later input leaves proof = none := by
  have blocked : ∀ {state : Inbox} {env : L1Env} {input : LandInput} {leaves : List Hash}
      {proof : List UInt8} {next : Inbox}, state.generationStartHeight = some start →
      state.checkpoint < start → land rules env state input leaves proof = some next → False := by
    intro state env input leaves proof next atStart under accepted
    obtain ⟨_, _, _, _, -, isStart', -, -, checks, -⟩ := land_spec.mp accepted
    obtain rfl := Option.some.inj (isStart'.symm.trans atStart)
    omega
  obtain ⟨g, isG⟩ : ∃ g, inbox.generation = some g := by
    cases generation : inbox.generation with
    | none => simp [Inbox.generationStartHeight, generation] at isStart
    | some g => exact ⟨g, rfl⟩
  have onward : ∀ {state : Inbox}, Steps rules inbox state →
      ∃ g', state.generation = some g' ∧ g ≤ g' ∧
        (g' = g → state.checkpoint < start ∧ state.generationStartHeight = some start) := by
    intro state steps
    induction steps with
    | refl => exact ⟨g, isG, Nat.le_refl _, fun _ ↦ ⟨below, isStart⟩⟩
    | @step state next _ step ih =>
      obtain ⟨g', isG', atLeast, stuck⟩ := ih
      rcases step_cases step with ⟨_, _, _, _, accepted⟩ |
        ⟨-, -, sameC, -, -, ⟨sameG, sameOrigins⟩ | ⟨current, _, isCurrent, isNext, -, -⟩⟩
      · refine ⟨g', ?_, atLeast, fun same ↦
          (blocked (stuck same).2 (stuck same).1 accepted).elim⟩
        obtain ⟨_, _, _, _, -, -, -, -, -, rfl⟩ := land_spec.mp accepted
        exact isG'
      · refine ⟨g', sameG.trans isG', atLeast, fun same ↦ ?_⟩
        have := stuck same
        simpa [Inbox.generationStartHeight, Inbox.originAt, sameG, sameOrigins, sameC] using this
      · have : current = g' := Option.some.inj (isCurrent.symm.trans isG')
        exact ⟨current + 1, isNext, by omega, fun same ↦ by omega⟩
  obtain ⟨g', isG', -, stuck⟩ := onward steps
  obtain ⟨under, atStart⟩ := stuck (Option.some.inj ((isG'.symm.trans sameGeneration).trans isG))
  cases result : land rules env later input leaves proof with
  | none => rfl
  | some _ => exact (blocked atStart under result).elim

/-- In every state of a history, a rolled-back one included, the owner's recovery for the current c
and nonce succeeds while the counters and R's words fit. The next generation starts at c, so a
landing can name c as its parent again (RECOV-8-34). `settings` are those that either recovery path
writes first (RECOV-8-21, RECOV-8-22). -/
theorem history_recovers_at_checkpoint {rules : LandRules} {guest : GuestRules}
    {valid : ExecutionValid} {adapters : Bridge.Adapters} {atStart : List Saved}
    {genesisHeight startHash : Nat} {trusted : Option L1State} {l1 : L1State}
    {past : List L1State} {settings : FallbackSettings} {l1Block timestamp validUntil : Nat}
    (history : History rules guest valid adapters atStart genesisHeight startHash trusted
      (l1 :: past)) :
    ∃ generation, l1.inbox.generation = some generation ∧
      (generation + 1 < limit48 → l1.inbox.recoveryNonce + 1 < limit256 → l1Block < limit256 →
        timestamp < limit256 → timestamp ≤ validUntil →
        ∃ next, recover { l1.inbox with settings } l1.inbox.owner l1Block timestamp
            ⟨l1.inbox.checkpoint, l1.inbox.recoveryNonce, validUntil, 0⟩ = some next ∧
          next.generation = some (generation + 1) ∧ next.checkpoint = l1.inbox.checkpoint ∧
          next.generationStartHeight = some l1.inbox.checkpoint) := by
  obtain ⟨_, _, same, ordered, -⟩ := history_state history
  obtain ⟨rfl, rfl⟩ := List.cons.inj same
  obtain ⟨generation, isCurrent, origins, -⟩ := ordered.current
  refine ⟨generation, isCurrent, fun gBound nBound lBound tBound fresh ↦ ?_⟩
  exact ⟨_, recover_succeeds isCurrent origins ordered.fits.1 ordered.fits.2 gBound nBound lBound
    tBound fresh, rfl, rfl, by simp [Inbox.generationStartHeight, Inbox.originAt]⟩

end Etna.Design.Settlement
