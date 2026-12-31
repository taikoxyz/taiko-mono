import EtnaModel.ValidatorState

namespace Etna.Design.ValidatorState

/-- A commit advances exactly one logical height and shifts the two-set pipeline.
H's updates cannot change the set signing H+1. -/
theorem commit_pipeline {s t : CommitState} {changes : List Validator}
    (ok : commit s changes = some t) :
    t.height = s.height+1 ∧ t.current = s.next ∧ t.last = s.current ∧
      update s.next changes = some t.next := by
  obtain ⟨next,updated,equal⟩ := Option.map_eq_some_iff.mp ok
  cases equal
  exact ⟨rfl,rfl,rfl,updated⟩

end Etna.Design.ValidatorState
