import Lean

/-! What the built libraries hold: only the standard axioms, definitions apart from proofs, and one
theorem for each headline claim. `RunAudit.lean` runs it, because the libraries define a `main`. -/
namespace EtnaAudit
open Lean Meta

def libraries : List Name := [`EtnaModel, `EtnaStatements, `EtnaProofs, `EtnaWitnesses, `EtnaVectors]

/-- Nothing that `names` use, through any number of steps, is an axiom beyond the standard three. -/
def checkAxioms (names : List Name) : CoreM Unit := do
  let env ← getEnv
  let mut todo := names
  let mut seen : NameSet := {}
  while !todo.isEmpty do
    let n := todo.head!
    todo := todo.tail!
    if seen.contains n then continue
    seen := seen.insert n
    let some info := env.find? n | continue
    if info.isAxiom && ![``propext, ``Classical.choice, ``Quot.sound].contains n then
      throwError "forbidden axiom {n}"
    let constructors := if let .inductInfo i := info then i.ctors else []
    todo := info.getUsedConstantsAsSet.toList ++ constructors ++ todo

/-- The theorem has the statement itself as its type, and the statement is a `Prop` definition. -/
def checkHeadline (theoremName statement : Name) : CoreM Unit := do
  let env ← getEnv
  let some info := env.find? theoremName | throwError "missing headline theorem {theoremName}"
  let some (.defnInfo claim) := env.find? statement | throwError "{statement} is not a definition"
  unless claim.type.isProp do throwError "{statement} is not a Prop"
  unless info.isTheorem && info.type.isConstOf statement do
    throwError "{theoremName} must be a theorem of exactly {statement}"
  checkAxioms [theoremName]

/-- Whether a written declaration proves something. Lean's own equations and projections do not
count. -/
def isProof (n : Name) (info : ConstantInfo) : MetaM Bool := do
  if (← findDeclarationRangesCore? n).isNone || (← getEnv).isProjectionFn n then return false
  match info with
  | .thmInfo _ | .axiomInfo _ | .opaqueInfo _ => return true
  | .defnInfo d => isProp d.type
  | _ => return false

/-- Check every declaration of the libraries and each `(theorem, statement)` pair. -/
def checkAll (headlines : List (Name × Name)) : CoreM Unit := do
  let env ← getEnv
  let mut owned : List Name := []
  for (n, info) in env.constants.map₁.toList do
    let some index := env.getModuleIdxFor? n | continue
    let library := env.header.moduleNames[index.toNat]!.getRoot
    unless libraries.contains library do continue
    owned := n :: owned
    if [`EtnaModel, `EtnaStatements].contains library then
      if ← (isProof n info).run' then throwError "{n} is a proof in {library}"
  if owned.isEmpty || headlines.isEmpty then throwError "nothing to check"
  checkAxioms owned
  for (theoremName, statement) in headlines do checkHeadline theoremName statement
  logInfo m!"audit: {owned.length} declarations and {headlines.length} headline theorems OK"

end EtnaAudit
