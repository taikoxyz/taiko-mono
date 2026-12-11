import ZkGasTraces.Check

/-!
# Guest width vectors

`corpusText` runs the step model on every step of the committed traces on each build of
`Target` and writes the steps whose gas after differs between a 64-bit and a 32-bit `usize`
(`testdata/zk_gas_vectors/guest-width-vectors.json`, schema in that directory's README). The
inputs are the traces' recorded pre-states; every expected value comes from `stepOutcomeOn`.

The export fails unless, on every step of the corpus, `usize64` gives the trace's `gas_after`
and `zk`, and `alethia32` gives `usize64`'s gas after and outcome, so a 32-bit build with
alethia-reth's adapters meters every corpus step as the traces record it. On a written row it
also requires `alethia32` to equal `usize64` in every field, and it fails on a step whose zk gas
differs between `usize32` and `usize64` while its gas after does not, which the row selection
would miss.
-/
namespace TaikoSpec.ZkGas.Traces.WidthExport

/-- The builds in the order each row lists them, with their field names. -/
def targets : List (String × Target) :=
  [("usize64", .usize64), ("usize32", .usize32), ("alethia32", .alethia32)]

/-- The field value of outcome `o`. -/
def outcomeKey : Outcome → String
  | .continue => "continue"
  | .success => "success"
  | .revert => "revert"
  | .haltKeep => "halt_keep"
  | .haltSpendAll => "halt_spend_all"
  | .newFrame => "new_frame"

/-- The zk gas the meter is charged for step result `r` from `pre`, saturated at `u64::MAX` as a
trace records it: the spawn estimate for a step that opens a frame, its gas otherwise, times the
opcode's multiplier (`checkAmount`). -/
def stepZk (pre : Pre) (r : StepResult) : Nat :=
  let mult := opcodeMult unzen pre.op
  satU64 (if r.outcome = .newFrame then (unzen.spawnEstimate pre.op).getD 0 * mult
    else (pre.gas - r.gasAfter) * mult)

/-- `s` as a JSON string. -/
def str (s : String) : String := (Lean.Json.str s).compress

/-- A JSON object with its keys in the given order. -/
def obj (fields : List (String × String)) : String :=
  "{" ++ ",".intercalate (fields.map fun (k, v) => str k ++ ":" ++ v) ++ "}"

/-- One step's expected values on one build. -/
def resultText (pre : Pre) (r : StepResult) : String :=
  obj [("gas_after", str (hexString r.gasAfter)), ("zk", str (hexString (stepZk pre r))),
       ("outcome", str (outcomeKey r.outcome)), ("branch", str r.branch.name)]

/-- A written step: the vector, the step's event index in its trace, its pre-state and its result
on each build of `targets`. -/
structure Row where
  vector : String
  event : Nat
  pre : Pre
  results : List StepResult

def rowText (row : Row) : String :=
  obj ([("vector", str row.vector), ("event", toString row.event), ("op", toString row.pre.op),
        ("gas", str (hexString row.pre.gas)),
        ("stack", "[" ++ ",".intercalate (row.pre.stack.map (str ∘ hexString)) ++ "]")] ++
      (targets.zip row.results).map fun ((key, _), r) => (key, resultText row.pre r))

/-- Step event `i` of vector `id` with its recorded result `out`: its row when `usize32`'s gas
after differs from `usize64`'s, after the checks above. -/
def stepRow (id : String) (i : Nat) (pre : Pre) (out : StepOut) : Except String (Option Row) := do
  let where_ := s!"{id}: event {i}"
  let results ← targets.mapM fun (key, t) =>
    (stepOutcomeOn t .unzen pre).mapError fun e => s!"{where_}: {key}: {e}"
  let [r64, r32, wide] := results | throw s!"{where_}: expected one result per build"
  unless r64.gasAfter = out.gasAfter ∧ stepZk pre r64 = out.zk do
    throw (s!"{where_}: usize64 gives gas_after {hexString r64.gasAfter} and zk " ++
      s!"{hexString (stepZk pre r64)}, the trace {hexString out.gasAfter} and {hexString out.zk}")
  unless wide.gasAfter = r64.gasAfter ∧ wide.outcome = r64.outcome do
    throw (s!"{where_}: alethia32 gives gas_after {hexString wide.gasAfter} " ++
      s!"({outcomeKey wide.outcome}), usize64 {hexString r64.gasAfter} ({outcomeKey r64.outcome})")
  if r32.gasAfter = r64.gasAfter then
    unless stepZk pre r32 = stepZk pre r64 do
      throw s!"{where_}: usize32's zk differs from usize64's with the same gas_after"
    return none
  unless wide = r64 do
    throw s!"{where_}: alethia32 branch {wide.branch.name}, usize64 branch {r64.branch.name}"
  return some { vector := id, event := i, pre, results }

/-- What an export covered. -/
structure Summary where
  vectors : Nat
  steps : Nat
  rows : List Row

/-- The rows of the traces `traces` (vector id, trace text), in that order. -/
def collect (traces : List (String × String)) : Except String Summary := do
  let mut steps := 0
  let mut rows := #[]
  for (id, text) in traces do
    let events ← (parseTrace text).mapError fun e => s!"{id}: {e}"
    for (event, i) in events.zipIdx do
      if let .step pre out := event then
        steps := steps + 1
        if let some row ← stepRow id i pre out then rows := rows.push row
  return { vectors := traces.length, steps, rows := rows.toList }

/-- The file's bytes: one row per line, rows in the order of `traces`, then by event. -/
def corpusText (s : Summary) : String :=
  "{\n  \"schema_version\": 1,\n  \"schedule\": \"unzen\",\n  \"rows\": [\n" ++
  ",\n".intercalate (s.rows.map fun row => "    " ++ rowText row) ++ "\n  ]\n}\n"

end TaikoSpec.ZkGas.Traces.WidthExport
