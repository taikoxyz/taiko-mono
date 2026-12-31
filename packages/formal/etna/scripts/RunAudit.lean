import Audit
open Lean

/-- The headline theorems and statements that spec-coverage.json names. -/
def headlines : IO (List (Name × Name)) := do
  let config ← IO.ofExcept (Json.parse (← IO.FS.readFile "spec-coverage.json"))
  let claims ← IO.ofExcept (config.getObjVal? "claims" >>= Json.getObj?)
  claims.toList.mapM fun (_, claim) => IO.ofExcept do
    return ((← claim.getObjValAs? String "theorem").toName, (← claim.getObjValAs? String "statement").toName)

def main : IO UInt32 := do
  initSearchPath (← findSysroot)
  let env ← importModules (EtnaAudit.libraries.toArray.map fun module => { module }) {}
  try
    let (_, state) ← (EtnaAudit.checkAll (← headlines)).toIO { fileName := "audit", fileMap := default } { env }
    for message in state.messages.toList do IO.println (← message.toString)
    return 0
  catch error =>
    IO.eprintln (toString error)
    return 1
