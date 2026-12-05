import EtnaModel.L2StakingProtocol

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
    unsettled + 2 + evidenceWindow ≤ config.withdrawalDelay := by
  simp only [L2Staking.Config.valid, decide_eq_true_eq] at accepted
  omega

theorem accepted_anchor_at_or_after_origin (origin : PerBlockCommittee.GenerationOrigin)
    (height anchorNumber : Nat) (carriesWitness : Bool)
    (accepted : anchorFitsOrigin origin height anchorNumber carriesWitness = true) :
    origin.l1Block ≤ anchorNumber := by
  simp only [anchorFitsOrigin, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact accepted.1.2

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

theorem advance_preserves_next_height (identity : ValidatorIdentity)
    (validators next : ValidatorState.CommitState)
    (target : List PerBlockCommittee.Member)
    (advanced : advanceValidators identity validators target = some next) :
    next.height = validators.height + 1 ∧ next.current = validators.next := by
  unfold advanceValidators ValidatorState.commit at advanced
  obtain ⟨_, _, advanced⟩ := Option.bind_eq_some_iff.mp advanced
  obtain ⟨_, _, advanced⟩ := Option.bind_eq_some_iff.mp advanced
  cases Option.some.inj advanced
  exact ⟨rfl, rfl⟩

private theorem overlap_bound (members : List PerBlockCommittee.Member) (a b : List Hash) :
    votingPower members a + votingPower members b ≤
      totalPower members + votingPower members (a.filter b.contains) := by
  induction members with
  | nil => simp [votingPower, totalPower]
  | cons member rest ih =>
    simp only [votingPower, totalPower, List.filter_cons, List.map_cons, List.sum_cons] at *
    have both : (List.filter b.contains a).contains member.key =
        (a.contains member.key && b.contains member.key) := by
      simp
    rw [both]
    cases a.contains member.key <;> cases b.contains member.key <;> simp_all <;> omega

/-- Quorum intersection over the selected set. Fallback key power contributes without
implying that the key has slashable collateral. -/
theorem strict_quorums_overlap (members : List PerBlockCommittee.Member) (a b : List Hash)
    (quorumA : 2 * totalPower members < 3 * votingPower members a)
    (quorumB : 2 * totalPower members < 3 * votingPower members b) :
    totalPower members < 3 * votingPower members (a.filter b.contains) := by
  have bound := overlap_bound members a b
  omega

/-- An accepted recovery is the owner's, names the current generation, checkpoint c and nonce,
and executes no later than its expiry. -/
theorem recover_checks_current_state {inbox next : Inbox} {caller l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization}
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    caller = inbox.owner ∧ inbox.generation = some authorization.generation ∧
      authorization.checkpoint = inbox.checkpoint ∧ authorization.nonce = inbox.recoveryNonce ∧
      timestamp ≤ authorization.validUntil := by
  unfold recover at accepted
  obtain ⟨generation, current, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  next checks =>
    obtain ⟨owner, named, checkpoint, nonce, fresh, _⟩ := checks
    exact ⟨owner, named ▸ current, checkpoint, nonce, fresh⟩
  next => contradiction

/-- An accepted recovery starts the next generation at the Inbox's checkpoint c with the
current L1 block, fallback hash and timing word. It leaves c unchanged and consumes the nonce. -/
theorem recover_origin_at_checkpoint {inbox next : Inbox} {caller l1Block timestamp : Nat}
    {authorization : RecoveryAuthorization}
    (accepted : recover inbox caller l1Block timestamp authorization = some next) :
    next.generation = some (authorization.generation + 1) ∧
      next.originAt (authorization.generation + 1) =
        some ⟨inbox.checkpoint, l1Block, timestamp, inbox.settings.keysHash, inbox.timing⟩ ∧
      next.checkpoint = inbox.checkpoint ∧ next.recoveryNonce = inbox.recoveryNonce + 1 := by
  unfold recover at accepted
  obtain ⟨generation, _, rest⟩ := Option.bind_eq_some_iff.mp accepted
  split at rest
  next checks =>
    obtain ⟨recorded, written, equal⟩ := Option.bind_eq_some_iff.mp rest
    cases Option.some.inj equal
    unfold recordOrigin at written
    split at written
    next =>
      cases Option.some.inj written
      simp [Inbox.originAt, checks.2.1]
    next => contradiction
  next => contradiction

/-- An accepted block start decodes the header field, whose generation is the chain's and whose
miss bitmap is the one LastCommit gives. An applied staking call receives both. -/
theorem blockStart_reads_header {rules : PerBlockCommittee.Rules} {staking : L2Staking.State}
    {origin : PerBlockCommittee.GenerationOrigin} {validators : ValidatorState.CommitState}
    {chainGeneration : Nat} {input : BlockStartInput} {result : BlockStartResult}
    (accepted : blockStart rules staking origin validators chainGeneration input = some result) :
    ∃ header, PerBlockCommittee.decodeExtraData input.extraData = some header ∧
      header.generation = chainGeneration ∧
      PerBlockCommittee.missBitmap (validators.height + 1 == origin.height + 1)
        (validators.last.members.map ValidatorState.Validator.address) input.parentCommitFlags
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
