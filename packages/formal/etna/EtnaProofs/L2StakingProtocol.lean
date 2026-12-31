import EtnaStatements.L2StakingProtocol
import EtnaProofs.Encoding
import EtnaProofs.L2Staking

namespace Etna.Design.L2StakingProtocol

/-- A height that back-pressure accepts is at most U above the checkpoint that the anchor proves. -/
theorem bound_caps_unsettled (unsettled checkpoint height : Nat)
    (accepted : withinUnsettled unsettled checkpoint height = true) :
    height - checkpoint ≤ unsettled := by
  simp only [withinUnsettled, Bool.and_eq_true, decide_eq_true_eq] at accepted
  omega

/-- An anchor that the origin check accepts is not older than the generation's L1 block. -/
theorem accepted_anchor_at_or_after_origin (origin : PerBlockCommittee.GenerationOrigin)
    (height anchorNumber : Nat) (carriesWitness : Bool)
    (accepted : anchorFitsOrigin origin height anchorNumber carriesWitness = true) :
    origin.l1Block ≤ anchorNumber := by
  simp only [anchorFitsOrigin, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact accepted.1.2

/-- A generation can have a valid anchor only if its L1 start fits extraData (CONS-3.4-4). -/
theorem anchor_origin_fits {origin : PerBlockCommittee.GenerationOrigin} {height : Nat}
    {bytes : List UInt8} {header : PerBlockCommittee.ExtraData} {witness : Bool}
    (decoded : PerBlockCommittee.decodeExtraData bytes = some header)
    (accepted : anchorFitsOrigin origin height header.anchorNumber witness = true) :
    origin.l1Block < limit48 := by
  have fits := (PerBlockCommittee.decodeExtraData_iff.mp decoded).1
  simp only [PerBlockCommittee.ExtraData.fits, decide_eq_true_eq] at fits
  exact Nat.lt_of_le_of_lt (accepted_anchor_at_or_after_origin _ _ _ _ accepted) fits.2.1

/-- An accepted recovery is the owner’s, names the current checkpoint c and nonce,
and executes no later than its expiry. -/
theorem recover_checks_current_state {inbox next : Inbox} {caller l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization}
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    caller = inbox.owner ∧ inbox.generation.isSome = true ∧
      authorization.checkpoint = inbox.checkpoint ∧ authorization.nonce = inbox.recoveryNonce ∧
      timestamp ≤ authorization.validUntil := by
  unfold recover at accepted
  obtain ⟨generation, current, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  next checks =>
    obtain ⟨owner, checkpoint, nonce, fresh, _⟩ := checks
    exact ⟨owner, by simp [current], checkpoint, nonce, fresh⟩
  next => contradiction

/-- An accepted recovery starts the next generation at the Inbox's checkpoint c with the
current L1 block, fallback hash and timing word. It leaves c unchanged and consumes the nonce. -/
theorem recover_origin_at_checkpoint {inbox next : Inbox} {caller l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization}
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    ∃ generation, inbox.generation = some generation ∧
      next.generation = some (generation + 1) ∧
      next.originAt (generation + 1) =
        some ⟨inbox.checkpoint, l1Block, timestamp, inbox.settings.keysHash, inbox.timing⟩ ∧
      next.checkpoint = inbox.checkpoint ∧ next.recoveryNonce = inbox.recoveryNonce + 1 := by
  unfold recover at accepted
  obtain ⟨generation, current, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  next checks =>
    obtain ⟨recorded, written, equal⟩ := Option.bind_eq_some_iff.mp rest
    cases Option.some.inj equal
    unfold recordOrigin at written
    split at written
    next =>
      cases Option.some.inj written
      exact ⟨generation, current, rfl, by simp [Inbox.originAt], rfl, rfl⟩
    next => contradiction
  next => contradiction

/-- Recovery clears the stop. Only the successor of nextRules may replace the schedule. -/
theorem recover_schedule {inbox next : Inbox} {caller l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization}
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    next.schedule.stopTime = 0 ∧
      (if authorization.rules = 0 then
        next.schedule = { inbox.schedule with stopTime := 0 }
      else
        authorization.rules = inbox.schedule.nextRules + 1 ∧ authorization.rules < limit48 ∧
        next.schedule = ⟨authorization.rules, authorization.rules, 0, 0⟩) := by
  unfold recover at accepted
  obtain ⟨_, _, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  next checks =>
    obtain ⟨_, written, equal⟩ := Option.bind_eq_some_iff.mp rest
    cases Option.some.inj equal
    obtain ⟨-, -, -, -, -, -, permitted⟩ := checks
    by_cases zero : authorization.rules = 0
    · simp [zero]
    · obtain ⟨successor, fits⟩ := permitted.resolve_left zero
      simp only [ite_eq_right zero, true_and, and_true]
      exact ⟨successor, fits⟩
  next => contradiction

theorem fresh_anchors_agree_on_schedule : Statements.FreshAnchorsAgreeOnSchedule := by
  intro before after origin generation firstTime lastTime blockTime parentTime current recorded
    firstFresh lastFresh parentFirst calls
  simp only [anchorFresh, decide_eq_true_eq] at firstFresh lastFresh
  suffices (after.generation = some generation ∧ after.originAt generation = some origin) ∧
      after.schedule.rulesetAt blockTime = before.schedule.rulesetAt blockTime ∧
      after.schedule.stopsAfter parentTime = before.schedule.stopsAfter parentTime from this.2
  induction calls with
  | refl => exact ⟨⟨current, recorded⟩, rfl, rfl⟩
  | rulesCall _ later earlier accepted ih =>
    obtain ⟨⟨sameGeneration, sameOrigin⟩, rulesSame, stopSame⟩ := ih
    refine ⟨⟨sameGeneration, sameOrigin⟩, Eq.trans ?_ rulesSame, Eq.trans ?_ stopSame⟩ <;>
      simp only [scheduleRules, Inbox.scheduleMaxAnchorAge, sameGeneration, sameOrigin,
        Option.map_some, Option.bind_eq_bind, Option.bind_some] at accepted <;>
      split at accepted <;> try contradiction
    · cases Option.some.inj accepted
      unfold RulesSchedule.rulesetAt
      dsimp only
      rw [ite_eq_right (by omega)]
      split <;> split <;> first | rfl | omega
    · cases Option.some.inj accepted
      rfl
  | stopCall _ later earlier accepted ih =>
    obtain ⟨⟨sameGeneration, sameOrigin⟩, rulesSame, stopSame⟩ := ih
    refine ⟨⟨sameGeneration, sameOrigin⟩, Eq.trans ?_ rulesSame, Eq.trans ?_ stopSame⟩ <;>
      simp only [scheduleStop, Inbox.scheduleMaxAnchorAge, sameGeneration, sameOrigin,
        Option.map_some, Option.bind_eq_bind, Option.bind_some] at accepted <;>
      split at accepted <;> try contradiction
    · cases Option.some.inj accepted
      rfl
    · cases Option.some.inj accepted
      unfold RulesSchedule.stopsAfter
      dsimp only
      rw [decide_eq_false (by omega), decide_eq_false (by omega)]
  | other _ sameSchedule sameGeneration sameOrigins ih =>
    rw [sameSchedule, sameGeneration, Inbox.originAt, sameOrigins]
    exact ih

/-- An accepted block start decodes the header field, whose generation is the chain's and whose
miss bitmap is the one LastCommit gives. An applied staking call receives both. -/
theorem blockStart_reads_header {rules : PerBlockCommittee.Rules} {staking : L2Staking.State}
    {origin : PerBlockCommittee.GenerationOrigin} {validators : ValidatorState.CommitState}
    {chainGeneration : Nat} {input : BlockStartInput} {result : BlockStartResult}
    (accepted : blockStart rules staking origin validators chainGeneration input = some result) :
    ∃ header, PerBlockCommittee.decodeExtraData input.extraData = some header ∧
      header.generation = chainGeneration ∧
      PerBlockCommittee.missBitmap (validators.height + 1 == origin.height + 1)
        (validators.last.map ValidatorState.Validator.address) input.parentCommitFlags
        (liveSeatWord staking) = some header.missBitmap ∧
      (input.stakingCall = .applied → result.staking = L2Staking.onBlockStart staking
        (validators.height + 1) L2Staking.systemCaller chainGeneration header.missBitmap true) := by
  unfold blockStart at accepted
  obtain ⟨header, decoded, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  · contradiction
  next sameGeneration =>
    obtain ⟨bitmap, computed, rest⟩ := Option.bind_eq_some_iff.mp rest
    split at rest
    · contradiction
    next sameBitmap =>
      have generation := Decidable.not_not.mp sameGeneration
      have bitmapEq : bitmap = header.missBitmap := by simpa using sameBitmap
      refine ⟨header, decoded, generation, bitmapEq ▸ computed, fun applied ↦ ?_⟩
      simp only [applied, Option.bind_eq_bind, Option.bind_some, Option.bind_eq_some_iff] at rest
      obtain ⟨_, _, equal⟩ := rest
      cases equal
      rw [generation]

/-! ### The committee a full store records -/

open PerBlockCommittee (Member SnapshotSeat compressedKey maxPower validKey)
open L2Staking (Bond SeatMember bondAt bondInSeat buildSnapshot)

private def recordMember (member : SeatMember) : Member :=
  ⟨compressedKey member.ckPrefix member.ckX, member.power⟩

private def recordWords : Option SeatMember → SnapshotSeat
  | none => default
  | some member => PerBlockCommittee.packSnapshotSeat member.ckPrefix member.ckX member.power

/-- Dropping the seat numbers of the occupied records leaves the records in seat order. -/
private theorem members_records : ∀ (seats : List (Option SeatMember)) (first : Nat),
    ((seats.zipIdx first).filterMap fun (record, index) ↦
        record.map fun member ↦ (index, member)).map (fun (_, member) ↦ recordMember member) =
      seats.filterMap (Option.map recordMember)
  | [], _ => rfl
  | none :: rest, first => by simpa using members_records rest (first + 1)
  | some member :: rest, first => by simpa using members_records rest (first + 1)

/-- Records whose fields fit and whose prefix is not zero decode to their members. -/
private theorem records_decode : ∀ seats : List (Option SeatMember),
    (∀ member, some member ∈ seats → 0 < member.ckPrefix ∧ member.ckPrefix < 2^8 ∧
      member.ckX < limit256 ∧ member.power < 2^64) →
    ((seats.map recordWords).filter (· != default)).mapM PerBlockCommittee.decodeSeat =
      some (seats.filterMap (Option.map recordMember))
  | [], _ => rfl
  | none :: rest, fits => by
    simpa [recordWords] using
      records_decode rest fun member listed ↦ fits member (List.mem_cons_of_mem _ listed)
  | some member :: rest, fits => by
    obtain ⟨positive, prefixFits, xFits, powerFits⟩ := fits member List.mem_cons_self
    have later := records_decode rest fun other listed ↦
      fits other (List.mem_cons_of_mem _ listed)
    have occupied : (recordWords (some member) != default) = true := by
      simp only [bne_iff_ne, ne_eq]
      intro zero
      have packed := congrArg SnapshotSeat.packed zero
      change member.ckPrefix + 2^8 * member.power = 0 at packed
      omega
    rw [List.map_cons, List.filter_cons, ite_eq_left occupied, List.mapM_cons, later, recordWords,
      PerBlockCommittee.decodeSeat_pack prefixFits xFits powerFits]
    rfl

private theorem valid_prefix {rules : PerBlockCommittee.Rules} {ckPrefix x : Nat}
    (xFits : x < limit256) (valid : validKey rules (compressedKey ckPrefix x) = true) :
    0 < ckPrefix ∧ ckPrefix < 2^8 := by
  have read : compressedKey ckPrefix x / limit256 = ckPrefix := by
    unfold compressedKey
    have positive : 0 < limit256 := Nat.two_pow_pos 256
    rw [Nat.add_comm, Nat.add_mul_div_right _ _ positive, Nat.div_eq_of_lt xFits, Nat.zero_add]
  simp only [validKey, read, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at valid
  rcases valid.1.1 with rfl | rfl <;> decide

/-- The bonds in the first `count` seats, in seat order. -/
private def seated (s : L2Staking.State) (count : Nat) : List Bond :=
  (List.range count).filterMap fun seat ↦ (bondInSeat s seat).bind (bondAt s)

private theorem stake_sum (f : Nat → Option Bond) : ∀ seats : List Nat,
    ((seats.map f).map fun bond ↦ (bond.map Bond.effStake).getD 0).sum =
      ((seats.filterMap f).map Bond.effStake).sum
  | [] => rfl
  | seat :: rest => by
    have ih := stake_sum f rest
    simp only [List.map_cons, List.sum_cons, List.filterMap_cons, ih]
    cases f seat <;> simp

/-- Rounding each power down keeps the total power within the total stake. -/
private theorem power_sum (unit : Nat) : ∀ bonds : List Bond,
    (bonds.map fun bond ↦ bond.effStake / unit).sum * unit ≤ (bonds.map Bond.effStake).sum
  | [] => by simp
  | bond :: rest => by
    have ih := power_sum unit rest
    have own := Nat.div_mul_le_self bond.effStake unit
    simp only [List.map_cons, List.sum_cons, Nat.add_mul]
    omega

/-- A full store records the members of the seated bonds and their total stake. -/
private theorem store_members (s : L2Staking.State) (height : Nat) :
    ∃ count, (buildSnapshot s height).seats.filterMap (Option.map recordMember) =
        (seated s count).map (fun bond ↦ ⟨compressedKey bond.key.ckPrefix bond.key.ckX,
          bond.effStake / s.config.vpUnit⟩) ∧
      (buildSnapshot s height).totalStake = ((seated s count).map Bond.effStake).sum := by
  refine ⟨min s.config.nMax L2Staking.seatLimit, ?_, stake_sum _ _⟩
  unfold buildSnapshot seated
  dsimp only
  rw [List.filterMap_append, List.filterMap_replicate_of_none rfl, List.append_nil,
    List.filterMap_map, List.filterMap_map, List.map_filterMap]
  refine congrArg (List.filterMap · _) (funext fun seat ↦ ?_)
  cases h : (bondInSeat s seat).bind (bondAt s) <;> simp [h, recordMember]

/-- An occupied record holds the key of a stored bond. -/
private theorem record_key {s : L2Staking.State} {height : Nat} {member : SeatMember}
    (listed : some member ∈ (buildSnapshot s height).seats) :
    ∃ id bond, bondAt s id = some bond ∧ member.ckPrefix = bond.key.ckPrefix ∧
      member.ckX = bond.key.ckX := by
  rcases List.mem_append.mp listed with inRecords | inPadding
  · obtain ⟨_, slotIn, recordIs⟩ := List.mem_map.mp inRecords
    obtain ⟨seat, -, rfl⟩ := List.mem_map.mp slotIn
    obtain ⟨bond, bondIs, rfl⟩ := Option.map_eq_some_iff.mp recordIs
    obtain ⟨id, -, found⟩ := Option.bind_eq_some_iff.mp bondIs
    exact ⟨id, bond, found, rfl, rfl⟩
  · cases List.eq_of_mem_replicate inPadding

/-- No two seats hold bonds with one compressed key, because ckAddr is a function of that key. -/
private theorem seated_keys {rules : PerBlockCommittee.Rules} {adapters : L2Staking.Adapters}
    {address : Hash → Nat} (registration : ValidRegistration rules adapters address)
    {s : L2Staking.State} (reachable : L2Staking.Reachable adapters s) (count : Nat) :
    ((seated s count).map fun bond ↦ compressedKey bond.key.ckPrefix bond.key.ckX).Nodup := by
  obtain ⟨-, -, one⟩ := L2Staking.reachable_seat_bijection reachable
  rw [List.nodup_iff_pairwise_ne, List.pairwise_map, seated, List.pairwise_filterMap]
  refine List.pairwise_lt_range.imp fun {first second} before bond found other foundOther same ↦ ?_
  obtain ⟨id, held, bondIs⟩ := Option.bind_eq_some_iff.mp found
  obtain ⟨otherId, otherHeld, otherIs⟩ := Option.bind_eq_some_iff.mp foundOther
  obtain ⟨⟨_, _, accepted⟩, lookup⟩ := L2Staking.reachable_keys_registered reachable bondIs
  obtain ⟨⟨_, _, otherAccepted⟩, otherLookup⟩ :=
    L2Staking.reachable_keys_registered reachable otherIs
  have addresses : bond.key.ckAddr = other.key.ckAddr := by
    rw [(registration _ _ _ accepted).2.2, (registration _ _ _ otherAccepted).2.2, same]
  rw [addresses, otherLookup] at lookup
  cases lookup
  exact absurd (one first second _ held otherHeld) (Nat.ne_of_lt before)

theorem snapshot_forms_committee : Statements.SnapshotFormsCommittee := by
  intro adapters rules address s unsettled evidenceWindow registration reachable valid supply
    occupied
  rcases L2Staking.reachable_snapshot_source reachable with none | ⟨stored, height, reached,
    config, stores⟩
  · exact absurd none occupied
  have seats : s.snapshot.seats = (buildSnapshot stored height).seats := by rw [stores]
  have total : s.snapshot.totalStake = (buildSnapshot stored height).totalStake := by rw [stores]
  have short : s.snapshot.seats.length = PerBlockCommittee.seatCount := by
    rw [seats]
    simp [buildSnapshot, L2Staking.seatLimit, PerBlockCommittee.seatCount]
    omega
  have members : snapshotMembers s.snapshot =
      s.snapshot.seats.filterMap (Option.map recordMember) := members_records s.snapshot.seats 0
  -- Each record holds a registered key and a power from 1 to 2^64 − 1.
  have records : ∀ member, some member ∈ s.snapshot.seats →
      member.ckX < limit256 ∧ validKey rules (compressedKey member.ckPrefix member.ckX) = true ∧
        0 < member.power ∧ member.power < 2^64 := by
    intro member listed
    obtain ⟨index, found⟩ := List.mem_iff_getElem?.mp listed
    have power := L2Staking.reachable_snapshot_power reachable valid (seat := index)
      (List.mem_filterMap.mpr ⟨(some member, index),
        List.mk_mem_zipIdx_iff_getElem?.mpr found, rfl⟩)
    obtain ⟨id, bond, bondIs, samePrefix, sameX⟩ := record_key (seats ▸ listed)
    obtain ⟨⟨_, _, accepted⟩, -⟩ := L2Staking.reachable_keys_registered reached bondIs
    obtain ⟨xFits, keyValid, -⟩ := registration _ _ _ accepted
    rw [samePrefix, sameX]
    exact ⟨xFits, keyValid, power⟩
  have validSet : PerBlockCommittee.validMembers rules (snapshotMembers s.snapshot) = true := by
    simp only [PerBlockCommittee.validMembers, Bool.and_eq_true, decide_eq_true_eq,
      List.all_eq_true, bne_iff_ne, ne_eq]
    refine ⟨⟨by simpa [snapshotMembers] using occupied, ?_, ?_, ?_⟩, fun member listed ↦ ?_⟩
    · rw [members, ← short]
      exact List.length_filterMap_le _ _
    · obtain ⟨count, bonds, -⟩ := store_members stored height
      rw [members, seats, bonds, List.map_map]
      exact seated_keys registration reached count
    · obtain ⟨count, bonds, stake⟩ := store_members stored height
      have rounded := power_sum stored.config.vpUnit (seated stored count)
      simp only [L2Staking.Config.valid, decide_eq_true_eq] at valid
      have unit : 867361738 ≤ stored.config.vpUnit := config ▸ valid.2.2.1
      have least := Nat.mul_le_mul_left
        ((seated stored count).map fun bond ↦ bond.effStake / stored.config.vpUnit).sum unit
      rw [members, seats, bonds, List.map_map]
      rw [total, stake] at supply
      show ((seated stored count).map fun bond ↦ bond.effStake / stored.config.vpUnit).sum ≤ _
      simp only [taikoSupply, maxPower] at supply ⊢
      omega
    · rw [members] at listed
      obtain ⟨_, record, read⟩ := List.mem_filterMap.mp listed
      obtain ⟨stored, rfl, rfl⟩ := Option.map_eq_some_iff.mp read
      obtain ⟨-, keyValid, positive, -⟩ := records stored record
      exact ⟨Nat.ne_of_gt positive, keyValid⟩
  have candidate : PerBlockCommittee.candidateMembers rules (snapshotWords s.snapshot).seats =
      some (snapshotMembers s.snapshot) := by
    have words : (snapshotWords s.snapshot).seats = s.snapshot.seats.map recordWords := rfl
    have decoded := records_decode s.snapshot.seats fun member listed ↦
      have ⟨xFits, keyValid, _, powerFits⟩ := records member listed
      have ⟨positive, prefixFits⟩ := valid_prefix xFits keyValid
      ⟨positive, prefixFits, xFits, powerFits⟩
    rw [PerBlockCommittee.candidateMembers, words, List.length_map, short, decoded, ← members]
    simp [validSet]
  refine ⟨candidate, fun threshold met ↦ ?_⟩
  unfold PerBlockCommittee.usableCandidate
  have bound : taikoSupply < PerBlockCommittee.forceFallback := by decide
  have fits : PerBlockCommittee.forceFallback < limit256 := by decide
  rw [ite_eq_left ⟨by omega, rfl, met, show s.snapshot.totalStake < limit256 by omega⟩]
  exact candidate

end Etna.Design.L2StakingProtocol
