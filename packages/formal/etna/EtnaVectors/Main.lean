import EtnaVectors.ValidatorState
import EtnaVectors.ExtraData
import EtnaVectors.SnapshotSeats
import EtnaVectors.MissBitmap
import EtnaVectors.FallbackKeys
import EtnaVectors.ChainId
import EtnaVectors.MinStake
import EtnaVectors.KeyAllowed

/-! `lake exe etna-vectors --write <dir>` writes the conformance vectors: `validator_state.json`,
`extra_data.json`, `snapshot_seats.json`, `miss_bitmap.json`, `fallback_keys.json`,
`min_stake.json`, `key_allowed.json` and `chain_id.json`. The generator checks the model output before writing. -/
namespace Etna.Vectors

def usage : String := "usage: etna-vectors --write <dir>"

/-- Every file's name and contents, or the first generator check that failed. -/
def outputs : Except String (List (String × String)) := do
  pure [
    ("validator_state.json", ValidatorState.file),
    ("extra_data.json", ← ExtraData.file),
    ("snapshot_seats.json", ← SnapshotSeats.file),
    ("miss_bitmap.json", ← MissBitmap.file),
    ("fallback_keys.json", ← FallbackKeys.file),
    ("min_stake.json", ← MinStake.file),
    ("key_allowed.json", ← KeyAllowed.file),
    ("chain_id.json", ← ChainId.file)]

def run : List String → IO UInt32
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

/-- The executable's entry point; Lake needs it to be the root `main`, the one declaration of
the package outside the `Etna` namespace (scripts/EtnaAudit.lean). -/
def main (args : List String) : IO UInt32 := Etna.Vectors.run args
