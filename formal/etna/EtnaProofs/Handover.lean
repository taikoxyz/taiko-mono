import EtnaModel.Handover
import EtnaProofs.L2Staking

namespace Etna.Design.Handover
open PerBlockCommittee
open PerBlockGuest (votingPower)

private theorem union_power_le (members : List Member) (p q : Member → Bool) :
    votingPower (members.filter fun m ↦ p m || q m) ≤
      votingPower (members.filter p) + votingPower (members.filter q) := by
  induction members with
  | nil => simp [votingPower]
  | cons m rest ih =>
    simp only [votingPower] at *
    cases hp : p m <;> cases hq : q m <;>
      simp [hp, hq] <;> omega

private theorem minimum_cover {members : List Member} {ready : Hash → Bool}
    {controller : Hash → Nat} (accepted : powerChecks members ready controller = true)
    (parties : List Nat)
    (covers : ∀ p, p ∈ parties ↔ ∃ m ∈ members, controller m.key = p) :
    4 ≤ parties.length := by
  simp only [powerChecks, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at accepted
  have all : members.filter (fun m ↦ parties.contains (controller m.key)) = members :=
    List.filter_eq_self.mpr fun m hm ↦ List.contains_iff_mem.mpr ((covers _).mpr ⟨m, hm, rfl⟩)
  have bound (ps : List Nat) (subset : ps ⊆ parties) :
      3 * votingPower (members.filter fun m ↦ ps.contains (controller m.key)) + ps.length ≤
        ps.length * votingPower members := by
    induction ps with
    | nil =>
      have empty : members.filter (fun m ↦ ([] : List Nat).contains (controller m.key)) = [] :=
        List.filter_eq_nil_iff.mpr (by simp)
      rw [empty]
      simp [votingPower]
    | cons p ps ih =>
      obtain ⟨m, hm, rfl⟩ := (covers p).mp (subset (by simp))
      have one := accepted.2 m hm
      have rest := ih (fun _ h ↦ subset (List.mem_cons_of_mem _ h))
      have union := union_power_le members (fun n ↦ controller n.key == controller m.key)
        (fun n ↦ ps.contains (controller n.key))
      simp only [List.contains_cons, List.length_cons, Nat.succ_mul]
      omega
  have total := bound parties (fun _ h ↦ h)
  rw [all] at total
  have pos : 0 < parties.length := by
    cases members with
    | nil => simp [votingPower] at accepted
    | cons m rest =>
      exact List.length_pos_of_mem ((covers _).mpr ⟨m, by simp, rfl⟩)
  by_cases small : parties.length ≤ 3
  · have := Nat.mul_le_mul_right (votingPower members) small
    omega
  · omega

/-- The DAO needs at least four distinct controllers even when each can run several keys. -/
theorem powerChecks_minimum_controllers {members : List Member} {ready : Hash → Bool}
    {controller : Hash → Nat} (accepted : powerChecks members ready controller = true) :
    4 ≤ (members.map fun m ↦ controller m.key).eraseDups.length := by
  apply minimum_cover accepted
  simp only [List.mem_eraseDups, List.mem_map, implies_true]

/-- Even with independent operators, a candidate with at most three keys cannot pass
the DAO's strict concentration check. This does not constrain consensus validity. -/
theorem powerChecks_minimum_size {members : List Member} {ready : Hash → Bool}
    {controller : Hash → Nat} (accepted : powerChecks members ready controller = true) :
    4 ≤ members.length := by
  have bound := minimum_cover accepted (members.map fun m ↦ controller m.key)
    (fun _ ↦ List.mem_map)
  simpa only [List.length_map] using bound

private theorem passes_power {rules : Rules} {o : Observation} {snapshot : L2Staking.Snapshot}
    (candidate : passes rules o snapshot = true) :
    ∃ members, candidateMembers rules (L2StakingProtocol.snapshotWords snapshot).seats = some members ∧
    2 * votingPower members < 3 * votingPower (members.filter fun m ↦ o.ready m.key) ∧
    (∀ m ∈ members, 3 * votingPower (members.filter fun n ↦
      o.controller n.key == o.controller m.key) < votingPower members) ∧
    4 ≤ (members.map fun m ↦ o.controller m.key).eraseDups.length := by
  unfold passes at candidate
  cases read : candidateMembers rules (L2StakingProtocol.snapshotWords snapshot).seats with
  | none => simp [read] at candidate
  | some members =>
    rw [read, Option.any_some] at candidate
    have parties := powerChecks_minimum_controllers candidate
    simp only [powerChecks, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at candidate
    exact ⟨members, rfl, candidate.1, candidate.2, parties⟩

/-- At both checks the full store postdates the generation origin and every relevant
effect on this chain. Both stored and live power must pass the readiness and control checks. -/
theorem handover_checks {rules : Rules} {origin : Nat} {scheduling execution : Option Observation}
    (allowed : mayLowerThreshold rules origin scheduling execution = true)
    {atCheck : Option Observation} (which : atCheck = scheduling ∨ atCheck = execution) :
    atCheck.isSome = true ∧ ∀ o, atCheck = some o →
      origin < o.state.snapshot.lastFullStoreHeight ∧
      (∀ a ∈ o.authorizations, a.dispatchRuledOut = true ∧ .outstanding ∉ a.routes ∧
        ∀ h released, .landed h released ∈ a.routes → (a.calls.all Change.isUpdate = false ∨ released = true) →
          h < o.state.snapshot.lastFullStoreHeight) ∧
      ∀ snapshot ∈ [o.state.snapshot, L2Staking.buildSnapshot o.state o.state.snapshot.height],
      ∃ members, candidateMembers rules (L2StakingProtocol.snapshotWords snapshot).seats = some members ∧
      2 * votingPower members < 3 * votingPower (members.filter fun m ↦ o.ready m.key) ∧
      (∀ m ∈ members, 3 * votingPower (members.filter fun n ↦
        o.controller n.key == o.controller m.key) < votingPower members) ∧
      4 ≤ (members.map fun m ↦ o.controller m.key).eraseDups.length := by
  have accepted : check rules origin atCheck = true := by
    cases h : check rules origin scheduling <;> cases k : check rules origin execution <;>
      simp [mayLowerThreshold, advance, h, k] at allowed
    rcases which with rfl | rfl <;> assumption
  cases atCheck with
  | none => contradiction
  | some o =>
    refine ⟨rfl, ?_⟩
    rintro _ equality
    cases equality
    simp only [check, Option.any_some, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
      at accepted
    obtain ⟨⟨fresh, history⟩, candidates⟩ := accepted
    refine ⟨fresh, ?_, ?_⟩
    · intro a ha
      have ok := history a ha
      simp [Authorization.reflected, Authorization.resolved, List.all_eq_true] at ok
      refine ⟨ok.1.1, ok.1.2, ?_⟩
      intro h released landed effect
      have recorded := ok.2 _ landed
      rcases effect with isForfeit | rfl
      · simpa [isForfeit] using recorded
      · simpa using recorded
    · intro snapshot hs
      exact passes_power (candidates snapshot hs)

/-- Forced fallback can waive the power checks for a raise or forfeiture. The freeze
and the exclusion of outstanding updates still apply. -/
theorem issue_requires_clear {rules : Rules} {origin : Nat} {phase next : Phase}
    {request : Request} (allowed : advance rules origin phase (.issue request) = some next) :
    phase = .idle ∧ next = .idle ∧
    (request.calls.any Change.isUpdate = true →
      ∀ a ∈ request.observation.authorizations, a.calls.any Change.isUpdate = true →
        a.dispatchRuledOut = true ∧ .outstanding ∉ a.routes) ∧
    (request.hasRelease = true →
      (request.maximumInEffect = true ∧ request.fallbackSigning = true) ∨
      ∀ s ∈ request.outcomes, passes rules request.observation
        (L2Staking.buildSnapshot s request.observation.state.snapshot.height) = true) := by
  simp only [advance] at allowed
  split at allowed
  next ok =>
    simp only [Bool.and_eq_true, beq_iff_eq] at ok
    refine ⟨ok.1, (Option.some.inj allowed).symm, ?_, ?_⟩
    · intro update a ha same
      have clear := ok.2
      simp only [Request.allowed, update, Bool.not_true, Bool.false_or, Bool.and_eq_true,
        List.all_eq_true] at clear
      simpa [same, Authorization.resolved] using clear.1 a ha
    · intro release
      have clear := ok.2
      simp [Request.allowed, Request.projectedStores, release, List.all_eq_true] at clear
      exact clear.2
  next => contradiction

private theorem prefix_mem_projections (s : L2Staking.State)
    {batches delivered remaining : List (List Change)}
    (nonempty : delivered ≠ []) (order : batches.Perm (delivered ++ remaining)) :
    delivered.flatten.foldl project s ∈ projections s batches.length batches := by
  induction delivered generalizing batches s with
  | nil => contradiction
  | cons batch rest ih =>
    rw [List.cons_append] at order
    obtain ⟨before, after, rfl⟩ := List.append_of_mem (order.mem_iff.mpr List.mem_cons_self)
    have length : (before ++ batch :: after).length = (before ++ after).length + 1 := by
      simp [Nat.add_assoc]
    rw [length, projections]
    refine List.mem_flatMap.mpr ⟨(batch, before.length), ?_, ?_⟩
    · rw [List.mk_mem_zipIdx_iff_getElem?, List.getElem?_append_right (Nat.le_refl _)]
      simp
    · simp only [List.flatten_cons, List.foldl_append, List.mem_cons,
        List.eraseIdx_append_of_length_le (Nat.le_refl _), Nat.sub_self, List.eraseIdx_cons_zero]
      by_cases empty : rest = []
      · simp [empty]
      · exact Or.inr (ih _ empty (List.perm_middle.symm.trans order).cons_inv)

/-- For an approved raise or forfeiture, both power bounds hold after each nonempty
prefix of whole batches in any delivery order unless forced fallback is confirmed. -/
theorem delivery_prefix_power {rules : Rules} {origin : Nat} {phase next : Phase}
    {request : Request} {delivered remaining : List (List Change)}
    (allowed : advance rules origin phase (.issue request) = some next)
    (release : request.hasRelease = true) (nonempty : delivered ≠ [])
    (order : (request.calls :: request.observation.authorizations.filterMap fun a ↦
      if a.resolved then none else some a.calls).Perm (delivered ++ remaining)) :
    (request.maximumInEffect = true ∧ request.fallbackSigning = true) ∨
    let o := request.observation
    let state := delivered.flatten.foldl project o.state
    let snapshot := L2Staking.buildSnapshot state o.state.snapshot.height
    snapshot ∈ request.projectedStores ∧
    ∃ members, candidateMembers rules (L2StakingProtocol.snapshotWords snapshot).seats = some members ∧
    2 * votingPower members < 3 * votingPower (members.filter fun m ↦ o.ready m.key) ∧
    (∀ m ∈ members, 3 * votingPower (members.filter fun n ↦
      o.controller n.key == o.controller m.key) < votingPower members) ∧
    4 ≤ (members.map fun m ↦ o.controller m.key).eraseDups.length := by
  rcases (issue_requires_clear allowed).2.2.2 release with forced | checked
  · exact Or.inl forced
  · have mem := prefix_mem_projections request.observation.state nonempty order
    exact Or.inr ⟨List.mem_map_of_mem mem, passes_power (checked _ mem)⟩

/-- A raise executed against the state the DAO checked leaves enough ready power
and at least four controllers, unless forced fallback was confirmed. -/
theorem raise_execution_power {rules : Rules} {origin : Nat} {phase next : Phase}
    {value : Nat} {o : Observation} {maximum fallback : Bool}
    {adapters : L2Staking.Adapters} {ctx : L2Staking.Context} {result : L2Staking.Result}
    (allowed : advance rules origin phase (.issue ⟨[.setMinStake value], o, maximum, fallback⟩) = some next)
    (raise : o.state.minStake < value)
    (executed : L2Staking.execute o.state adapters ctx (.setMinStake value) = some result) :
    (maximum = true ∧ fallback = true) ∨
    let snapshot := L2Staking.buildSnapshot result.state o.state.snapshot.height
    ∃ members, candidateMembers rules (L2StakingProtocol.snapshotWords snapshot).seats = some members ∧
    2 * votingPower members < 3 * votingPower (members.filter fun m ↦ o.ready m.key) ∧
    (∀ m ∈ members, 3 * votingPower (members.filter fun n ↦
      o.controller n.key == o.controller m.key) < votingPower members) ∧
    4 ≤ (members.map fun m ↦ o.controller m.key).eraseDups.length := by
  have clear := (issue_requires_clear allowed).2.2.2
  rcases clear (by simp [Request.hasRelease, raise]) with forced | checked
  · exact Or.inl forced
  rw [L2Staking.execute_set_min_stake] at executed
  split at executed
  · cases Option.some.inj executed
    apply Or.inr
    apply passes_power
    apply checked
    simp [Request.outcomes, projections, List.zipIdx, project]
  · contradiction

/-- Once scheduling succeeds, even a sequence of successful actions cannot reopen
issuance without a candidate commit or all three facts needed for abandonment. -/
theorem freeze_until_commit_or_abandon {rules : Rules} {origin : Nat} {phase : Phase}
    {actions : List Action} (locked : phase ≠ .idle)
    (done : actions.foldlM (advance rules origin) phase = some .idle) :
    .candidateCommit ∈ actions ∨ .abandon true true true ∈ actions := by
  induction actions generalizing phase with
  | nil =>
    change some phase = some Phase.idle at done
    exact False.elim (locked (Option.some.inj done))
  | cons action rest ih =>
    rw [List.foldlM_cons] at done
    cases step : advance rules origin phase action with
    | none => simp [step] at done
    | some next =>
      simp only [step, Option.bind_eq_bind, Option.bind_some] at done
      by_cases still : next ≠ .idle
      · rcases ih still done with commit | abort
        · exact Or.inl (List.mem_cons_of_mem _ commit)
        · exact Or.inr (List.mem_cons_of_mem _ abort)
      · have idle := Decidable.of_not_not still
        subst next
        cases action with
        | candidateCommit => exact Or.inl List.mem_cons_self
        | abandon clear maximum fallback =>
          simp [advance] at step
          obtain ⟨_, rfl, rfl, rfl⟩ := step
          exact Or.inr List.mem_cons_self
        | issue request => exact False.elim (locked (issue_requires_clear step).1)
        | _ => simp [advance] at step

end Etna.Design.Handover
