import EtnaModel.L2StakingProtocol
import EtnaProofs.Encoding

namespace Etna.Design.L2StakingProtocol

theorem bound_caps_unsettled (unsettled checkpoint height : Nat)
    (accepted : withinUnsettled unsettled checkpoint height = true) :
    height - checkpoint ≤ unsettled := by
  simp only [withinUnsettled, Bool.and_eq_true, decide_eq_true_eq] at accepted
  omega

theorem target_unsettled_valid : validUnsettled targetUnsettled = true := by decide

theorem delay_covers_unsettled_and_evidence (config : L2Staking.Config)
    (unsettled evidenceWindow : Nat)
    (accepted : config.valid unsettled evidenceWindow = true) :
    unsettled + L2Staking.storeInterval + 1 + evidenceWindow ≤ config.withdrawalDelay := by
  simp only [L2Staking.Config.valid, decide_eq_true_eq] at accepted
  omega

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

theorem threshold_requires_owner (owner caller : Nat) (settings next : FallbackSettings)
    (value : Nat) (accepted : setMinTotalStake owner caller settings value = some next) :
    caller = owner := by
  unfold setMinTotalStake at accepted
  split at accepted
  · rename_i checked
    exact checked.1
  · contradiction

theorem recorded_origin_uses_fallback_hash (inbox next : Inbox)
    (generation height l1Block timestamp : Nat)
    (accepted : recordOrigin inbox generation height l1Block timestamp = some next) :
    (next.originAt generation).map PerBlockCommittee.GenerationOrigin.fallbackKeysHash =
      some inbox.settings.keysHash := by
  unfold recordOrigin at accepted
  split at accepted
  · cases Option.some.inj accepted
    simp [Inbox.originAt]
  · contradiction

theorem recorded_origin_keeps_earlier (inbox next : Inbox)
    (generation old height l1Block timestamp : Nat) (distinct : old ≠ generation)
    (accepted : recordOrigin inbox generation height l1Block timestamp = some next) :
    next.originAt old = inbox.originAt old := by
  unfold recordOrigin at accepted
  split at accepted
  · cases accepted
    simp [Inbox.originAt, Ne.symm distinct]
  · contradiction

theorem recorded_origin_uses_timing (inbox next : Inbox)
    (generation height l1Block timestamp : Nat)
    (accepted : recordOrigin inbox generation height l1Block timestamp = some next) :
    (next.originAt generation).map PerBlockCommittee.GenerationOrigin.timing =
      some inbox.timing := by
  unfold recordOrigin at accepted
  split at accepted
  · cases Option.some.inj accepted
    simp [Inbox.originAt]
  · contradiction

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

/-- Within a generation, a block's ruleset depends only on its timestamp and its planned stop only
on its parent's, not on which anchor the proposer picked (section 10.1). `before` and `after` are
the Inbox at two anchors that are both fresh for the block (CONS-3.4-8), with any calls of the
generation between them. An owner call between the anchors comes less than `maxAnchorAge` before the
block's timestamp, so neither the value it sets nor the value it replaces applies to the block. -/
theorem fresh_anchors_agree_on_schedule {before after : Inbox}
    {origin : PerBlockCommittee.GenerationOrigin}
    {generation firstTime lastTime blockTime parentTime : Nat}
    (current : before.generation = some generation)
    (recorded : before.originAt generation = some origin)
    (firstFresh : anchorFresh origin blockTime firstTime = true)
    (lastFresh : anchorFresh origin blockTime lastTime = true)
    (parentFirst : parentTime ≤ blockTime)
    (calls : CallsBetween firstTime lastTime before after) :
    after.schedule.rulesetAt blockTime = before.schedule.rulesetAt blockTime ∧
      after.schedule.stopsAfter parentTime = before.schedule.stopsAfter parentTime := by
  simp only [anchorFresh, decide_eq_true_eq] at firstFresh lastFresh
  suffices (after.generation = some generation ∧ after.originAt generation = some origin) ∧
      after.schedule.rulesetAt blockTime = before.schedule.rulesetAt blockTime ∧
      after.schedule.stopsAfter parentTime = before.schedule.stopsAfter parentTime from this.2
  induction calls with
  | refl => exact ⟨⟨current, recorded⟩, rfl, rfl⟩
  | scheduleRules _ later earlier accepted ih =>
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
  | scheduleStop _ later earlier accepted ih =>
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

end Etna.Design.L2StakingProtocol
