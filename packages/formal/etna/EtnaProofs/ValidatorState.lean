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

/-- H's updated NextValidators become the set signing H+2. Changes returned at H+1 cannot
move their activation earlier or replace that signing set. -/
theorem hplus2 {s t u : CommitState} {atH atNext : List Validator}
    (first : commit s atH = some t) (second : commit t atNext = some u) :
    t.current = s.next ∧ u.current = t.next ∧ update s.next atH = some u.current := by
  obtain ⟨_,current,_,updated⟩ := commit_pipeline first
  have shifted := (commit_pipeline second).2.1
  exact ⟨current,shifted,shifted ▸ updated⟩

end Etna.Design.ValidatorState
