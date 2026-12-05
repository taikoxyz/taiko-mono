import EtnaVectors.ValidatorState

/-! `lake exe etna-vectors --write <dir>` writes the conformance vectors
(`validator_state.json`). The output depends only on the model and this generator, so two
runs are byte-identical. -/
namespace Etna.Vectors

def usage : String := "usage: etna-vectors --write <dir>"

def run : List String → IO UInt32
  | ["--write", dir] => do
    IO.FS.createDirAll dir
    IO.FS.writeFile (System.FilePath.mk dir / "validator_state.json") ValidatorState.file
    IO.println ("etna-vectors: wrote validator-state vectors to " ++ dir)
    return 0
  | _ => do
    IO.eprintln usage
    return 2

end Etna.Vectors

/-- The executable's entry point; Lake needs it to be the root `main`, the one declaration of
the package outside the `Etna` namespace (scripts/EtnaAudit.lean). -/
def main (args : List String) : IO UInt32 := Etna.Vectors.run args
