import EtnaModel.PerBlockCommittee
import EtnaVectors.Json

/-! `extra_data.json`: the 29-byte `extraData` header field (ENC-A-10, ENC-A-10c) and the
block-start calldata built from it (ENC-A-10d). Accepted cases are encoded from their fields by
`PerBlockCommittee.encodeExtraData` and decoded back; every case's verdict and fields come from
`PerBlockCommittee.decodeExtraData`. -/
namespace Etna.Vectors.ExtraData
open Etna.Design PerBlockCommittee

/-- What ENC-A-10 rules out, read from its text: a length other than 29 bytes, a first byte
other than 0x64. -/
def rejections (bytes : List UInt8) : List String :=
  (if bytes.length = 29 then [] else ["length"]) ++
    (if bytes.head? = some 100 then [] else ["first-byte"])

def decoded (name : String) (bytes : List UInt8) : Except String JVal := do
  let reasons := rejections bytes
  match decodeExtraData bytes with
  | some x =>
    ensure (reasons.isEmpty && x.fits && encodeExtraData x == bytes &&
        (onBlockStartCalldata x).length == 68)
      ("extra_data " ++ name ++ ": the decoder accepts bytes that are not ENC-A-10's")
    pure (jObj [
      ("id", jStr name), ("rules", jStrs ["ENC-A-10", "ENC-A-10c", "ENC-A-10d"]),
      ("extraData", jHex bytes),
      ("expect", jObj [
        ("valid", jBool true), ("reasons", jStrs []),
        ("generation", jNat x.generation), ("anchorNumber", jNat x.anchorNumber),
        ("missBitmap", jUint 16 x.missBitmap),
        ("missedSeats", jRow ((setBits 128 x.missBitmap).map jNat)),
        ("onBlockStartCalldata", jHex (onBlockStartCalldata x))])])
  | none =>
    ensure (!reasons.isEmpty) ("extra_data " ++ name ++ ": the decoder rejects ENC-A-10 bytes")
    pure (jObj [
      ("id", jStr name), ("rules", jStrs ["ENC-A-10", "CONS-3.2-5", "CONS-3.4-8"]),
      ("extraData", jHex bytes),
      ("expect", jObj [
        ("valid", jBool false), ("reasons", jStrs reasons),
        ("generation", jNull), ("anchorNumber", jNull), ("missBitmap", jNull),
        ("missedSeats", jNull), ("onBlockStartCalldata", jNull)])])

/-- An accepted case: the encoding of the fields, which must decode to the same fields. -/
def encoded (name : String) (generation anchorNumber bitmap : Nat) : Except String JVal := do
  let x : ExtraData := ⟨generation, anchorNumber, bitmap⟩
  ensure (x.fits && decide (decodeExtraData (encodeExtraData x) = some x))
    ("extra_data " ++ name ++ ": the fields do not round-trip")
  decoded name (encodeExtraData x)

def zeros (n : Nat) : List UInt8 := List.replicate n 0

def file : Except String String := do
  let cases ← [
    encoded "all-zero" 0 0 0,
    encoded "all-max" (2^48 - 1) (2^48 - 1) (2^128 - 1),
    encoded "typical" 3 21000000 (2^1 + 2^9 + 2^64),
    encoded "seat-0-missed" 1 100 1,
    encoded "seat-127-missed" 1 100 (2^127),
    encoded "seats-7-and-8-byte-boundary" 1 100 (2^7 + 2^8),
    encoded "generation-max" (2^48 - 1) 0 0,
    encoded "anchor-max" 0 (2^48 - 1) 0,
    encoded "sequential-bytes" 0x010203040506 0x0708090a0b0c 0x0d0e0f101112131415161718191a1b1c,
    decoded "empty" [],
    decoded "first-byte-only" [100],
    decoded "28-bytes" (100 :: zeros 27),
    decoded "30-bytes" (100 :: zeros 29),
    decoded "trailing-byte" (encodeExtraData ⟨3, 21000000, 2^1⟩ ++ [0]),
    decoded "first-byte-0x00" (0 :: zeros 28),
    decoded "first-byte-0x63" (99 :: zeros 28),
    decoded "first-byte-0x65" (101 :: zeros 28),
    decoded "first-byte-0xff" (255 :: zeros 28),
    decoded "short-and-wrong-first-byte" (0 :: zeros 10)].mapM id
  pure (jObj [
    ("schema", jStr "etna-current-extra-data-1"),
    ("model", jStr "Etna.Design.PerBlockCommittee.decodeExtraData, encodeExtraData, onBlockStartCalldata"),
    ("vectors", jArr cases)] 0 ++ "\n")

end Etna.Vectors.ExtraData
