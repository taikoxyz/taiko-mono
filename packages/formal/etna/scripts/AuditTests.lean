import Audit
open Lean Elab Command EtnaAudit

namespace Fixture
def Claim : Prop := True
def value : Nat := 0
theorem exact : Claim := True.intro
theorem weakened : True ∨ Claim := Or.inl True.intro
set_option linter.defProp false in
def disguised : Claim := True.intro
axiom assumed : Claim
theorem unsound : Claim := assumed
end Fixture

run_elab do
  let rejects (label : String) (action : CoreM Unit) : CoreM Unit := do
    let passed ← try action; pure true catch _ => pure false
    if passed then throwError "the audit accepts {label}"
  let proves (n : Name) : CoreM Bool := do (isProof n (← getConstInfo n)).run'
  checkHeadline `Fixture.exact `Fixture.Claim
  rejects "a weakened headline" (checkHeadline `Fixture.weakened `Fixture.Claim)
  rejects "a missing headline" (checkHeadline `Fixture.missing `Fixture.Claim)
  rejects "a definition as a headline" (checkHeadline `Fixture.disguised `Fixture.Claim)
  rejects "a statement that is no Prop" (checkHeadline `Fixture.exact `Fixture.value)
  rejects "another axiom" (checkHeadline `Fixture.unsound `Fixture.Claim)
  unless (← proves `Fixture.exact) && (← proves `Fixture.disguised) && !(← proves `Fixture.value) do
    throwError "the audit does not tell proofs from definitions"
