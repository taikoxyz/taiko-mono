import ZkGasTraces.WidthVectors

/-! CLI for exporting the Lean-generated guest width vectors from the corpus traces, or checking
the committed file for drift. -/
open TaikoSpec.ZkGas.Traces.WidthExport

def usage : String :=
  "usage: generate-width-vectors [--check] <corpus-dir> <guest-width-vectors.json>"

/-- Every trace of the corpus at `dir`, `traces/<id>.jsonl`, by id in byte order. -/
def readTraces (dir : System.FilePath) : IO (List (String × String)) := do
  let traces := dir / "traces"
  unless ← traces.isDir do throw (IO.userError s!"{traces} does not exist")
  let ids := (← traces.readDir).toList.filterMap fun entry =>
    let path : System.FilePath := entry.fileName
    if entry.fileName.startsWith "." || path.extension != some "jsonl" then none
    else path.fileStem
  let ids := ids.mergeSort fun a b => decide (a ≤ b)
  ids.mapM fun id => return (id, ← IO.FS.readFile (traces / s!"{id}.jsonl"))

/-- The export of the corpus at `dir`, or the reason it fails. -/
def exportCorpus (dir : String) : IO (Except String Summary) := do
  return collect (← readTraces dir)

def report (s : Summary) : String :=
  s!"{s.vectors} vectors, {s.steps} steps on {targets.length} builds; " ++
    s!"alethia32 meters every step as usize64; {s.rows.length} steps where usize32 differs"

/-- Generate the width vectors, or compare them without rewriting the committed file. -/
def main (args : List String) : IO UInt32 := do
  match args with
  | ["--check", dir, path] =>
    match ← exportCorpus dir with
    | .error e =>
      IO.eprintln s!"width vectors: {e}"
      return 1
    | .ok s =>
      unless ← (System.FilePath.mk path).pathExists do
        IO.eprintln s!"width vectors missing: {path}"
        return 1
      unless (← IO.FS.readFile path) == corpusText s do
        IO.eprintln s!"width vectors drift: regenerate {path} with generate-width-vectors"
        return 1
      IO.println s!"width vectors: {report s}; {path} matches"
      return 0
  | [dir, path] =>
    if dir.startsWith "--" || path.startsWith "--" then
      IO.eprintln usage
      return 2
    match ← exportCorpus dir with
    | .error e =>
      IO.eprintln s!"width vectors: {e}"
      return 1
    | .ok s =>
      IO.FS.writeFile path (corpusText s)
      IO.println s!"width vectors: {report s}; wrote {path}"
      return 0
  | _ =>
    IO.eprintln usage
    return 2
