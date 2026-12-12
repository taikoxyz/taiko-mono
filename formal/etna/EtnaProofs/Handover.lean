import EtnaModel.Handover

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

end Etna.Design.Handover
