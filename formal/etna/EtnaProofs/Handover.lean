import EtnaModel.Handover

namespace Etna.Design.Handover
open PerBlockCommittee
open PerBlockGuest (votingPower)

private theorem member_power_le {members : List Member} {m : Member} (mem : m ∈ members) :
    m.power ≤ votingPower members := by
  induction members with
  | nil => contradiction
  | cons first rest ih =>
    simp only [List.mem_cons] at mem
    simp only [votingPower, List.map_cons, List.sum_cons] at *
    rcases mem with rfl | later
    · omega
    · have := ih later
      omega

/-- Even with independent operators, a candidate with at most three keys cannot pass
the DAO's strict concentration check. This does not constrain consensus validity. -/
theorem powerChecks_minimum_size {members : List Member} {ready : Hash → Bool}
    {controller : Hash → Nat} (accepted : powerChecks members ready controller = true) :
    4 ≤ members.length := by
  simp only [powerChecks, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at accepted
  have small : ∀ m ∈ members, 3 * m.power < votingPower members := by
    intro m mem
    have bound := accepted.2 m mem
    have part := member_power_le (members := members.filter
      (fun n ↦ controller n.key == controller m.key)) (m := m)
      (List.mem_filter.mpr ⟨mem, by simp⟩)
    omega
  match members with
  | [] => simp [votingPower] at accepted
  | [_] | [_, _] | [_, _, _] => simp [votingPower] at small; omega
  | _ :: _ :: _ :: _ :: _ => simp

end Etna.Design.Handover
