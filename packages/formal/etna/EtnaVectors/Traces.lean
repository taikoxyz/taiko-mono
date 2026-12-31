import EtnaVectors.Json

/-! What the random runs of the staking ledger and of the Inbox share. Seeds are fixed, so two runs
of the generator write the same bytes. -/
namespace Etna.Vectors.Traces
open Etna.Design.Encoding (bytesBE)

/-- SplitMix64. -/
abbrev Random := StateM UInt64

def below (n : Nat) : Random Nat := do
  let seed := (← get) + 0x9e3779b97f4a7c15
  set seed
  let z := (seed ^^^ (seed >>> 30)) * 0xbf58476d1ce4e5b9
  let z := (z ^^^ (z >>> 27)) * 0x94d049bb133111eb
  return (z ^^^ (z >>> 31)).toNat % n

def pick (values : List Nat) : Random Nat := do
  return values.getD (← below values.length) 0

def oneIn (n : Nat) : Random Bool := do return (← below n) = 0

/-- `usual`, but one time in `n` a value of `other`. -/
def mostly (n usual : Nat) (other : Random Nat) : Random Nat := do
  if ← oneIn n then other else return usual

/-- The bytes of fields, each given as its width and its value. -/
def encode (fields : List (Nat × Nat)) : List UInt8 :=
  fields.flatMap fun (width, value) ↦ bytesBE width value

/-- A polynomial in the words modulo the prime 2^32 − 5, so a change of one word alone shows unless
it is a multiple of that prime. -/
def digest (words : List Nat) : Nat :=
  words.foldl (fun sum word ↦ (sum * 1000003 + word) % (2^32 - 5)) 0

/-- The file `name` of `runs`, each given as JSON with the operations that it made and whether each
was accepted. Every one of `operations` must be accepted and rejected at least once. -/
def file (name : String) (operations : List Nat) (runs : List (JVal × List (Nat × Bool)))
    (fields : List (String × JVal) := []) : Except String String := do
  let outcomes := runs.flatMap Prod.snd
  for operation in operations do
    for accepted in [true, false] do
      ensure (outcomes.contains (operation, accepted))
        (s!"{name}: no call of operation {operation} is " ++
          if accepted then "accepted" else "rejected")
  pure (jObj ([("schema", jStr s!"etna-current-{name}-1")] ++ fields ++
    [("runs", jArr (runs.map Prod.fst))]) 0 ++ "\n")

end Etna.Vectors.Traces
