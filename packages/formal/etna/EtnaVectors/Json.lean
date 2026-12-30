import EtnaModel.Encoding

/-! A minimal deterministic JSON renderer for the conformance vectors.

A value is rendered at an indentation depth. `jObj` and `jArr` spread over lines; `jRow` and `jStrs`
stay on one line. Keys keep the order they are written in, so two runs render the same bytes. -/
namespace Etna.Vectors

/-- A JSON value, rendered at an indentation depth. -/
abbrev JVal := Nat → String

def indentation (depth : Nat) : String := "".pushn ' ' (2*depth)

def escapeChar (c : Char) : String :=
  if c = '"' then "\\\"" else if c = '\\' then "\\\\" else if c = '\n' then "\\n" else c.toString

def jStr (s : String) : JVal := fun _ => "\"" ++ String.join (s.toList.map escapeChar) ++ "\""

def jNat (n : Nat) : JVal := fun _ => Nat.repr n

def jBool (b : Bool) : JVal := fun _ => if b then "true" else "false"

def jNull : JVal := fun _ => "null"

def jArr (items : List JVal) : JVal := fun d =>
  if items.isEmpty then "[]" else
    "[\n" ++ String.intercalate ",\n" (items.map fun v => indentation (d+1) ++ v (d+1)) ++ "\n" ++
      indentation d ++ "]"

def jObj (fields : List (String × JVal)) : JVal := fun d =>
  if fields.isEmpty then "{}" else
    "{\n" ++ String.intercalate ",\n" (fields.map fun (k, v) => indentation (d+1) ++ jStr k 0 ++ ": " ++ v (d+1)) ++
      "\n" ++ indentation d ++ "}"

/-- A one-line array. -/
def jRow (items : List JVal) : JVal := fun _ => "[" ++ String.intercalate ", " (items.map fun v => v 0) ++ "]"

def hexDigit (n : Nat) : Char := Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- A byte string: `0x` and two lowercase hex digits per byte. -/
def jHex (bytes : List UInt8) : JVal :=
  jStr (String.ofList ('0' :: 'x' :: bytes.flatMap fun b => [hexDigit (b.toNat / 16), hexDigit (b.toNat % 16)]))

/-- An unsigned integer as its `width`-byte big-endian encoding, in hex. -/
def jUint (width n : Nat) : JVal := jHex (Etna.Design.Encoding.bytesBE width n)

/-- A one-line array of strings. -/
def jStrs (items : List String) : JVal := jRow (items.map jStr)

/-- The positions below `width` of the bits set in `n`, ascending. -/
def setBits (width n : Nat) : List Nat := (List.range width).filter n.testBit

/-- Stops the generator with `message` unless `ok`: a file is written only when the model agrees
with the generator's own reading of the cases that it checks. -/
def ensure (ok : Bool) (message : String) : Except String Unit :=
  if ok then pure () else throw message

end Etna.Vectors
