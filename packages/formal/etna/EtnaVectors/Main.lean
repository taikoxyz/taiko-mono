import EtnaVectors.InboxTraces
import EtnaVectors.SharedVectors
import EtnaVectors.SnapshotSeats
import EtnaVectors.StakingTraces

/-! `lake exe etna-vectors --write <dir>` writes the conformance vectors `snapshot_seats.json`,
`staking_traces.json` and `inbox_traces.json`. The generator checks the model output before writing.
`--check <file>` compares the model with the shared vectors in that file. -/
namespace Etna.Vectors

def usage : String := "usage: etna-vectors --write <dir> | --check <vectors.json>"

/-- Every file's name and contents, or the first generator check that failed. -/
def outputs : Except String (List (String × String)) := do
  pure [
    ("snapshot_seats.json", ← SnapshotSeats.file),
    ("staking_traces.json", ← StakingTraces.file),
    ("inbox_traces.json", ← InboxTraces.file)]

def run : List String → IO UInt32
  | ["--check", file] => do
    match SharedVectors.check (← IO.FS.readFile file) with
    | .error message => do
      IO.eprintln ("etna-vectors: " ++ file ++ message)
      return 1
    | .ok count => do
      IO.println (s!"etna-vectors: the model agrees with {count} cases of " ++ file)
      return 0
  | ["--write", dir] =>
    match outputs with
    | .error message => do
      IO.eprintln ("etna-vectors: " ++ message)
      return 1
    | .ok files => do
      IO.FS.createDirAll dir
      for (name, text) in files do
        IO.FS.writeFile (System.FilePath.mk dir / name) text
      IO.println ("etna-vectors: wrote " ++ toString files.length ++ " vector files to " ++ dir)
      return 0
  | _ => do
    IO.eprintln usage
    return 2

end Etna.Vectors

/-- The executable's entry point; Lake needs it to be the root `main`. -/
def main (args : List String) : IO UInt32 := Etna.Vectors.run args
