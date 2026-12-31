import Lean.Data.Json
import EtnaVectors.Json
import EtnaVectors.Keys

/-! `lake exe etna-vectors --check <file>` compares the model's encodings with
`testdata/etna_vectors/vectors.json`, which the contracts, the node and the guests share. The model
does not hash, so a hash in the file is an input here. -/
namespace Etna.Vectors.SharedVectors
open Design Design.PerBlockCommittee Keys
open Encoding (readBE)

/-- A value of the file and its path. -/
private structure Case where
  path : String
  json : Lean.Json

private def Case.fail {α : Type} (c : Case) (problem : String) : Except String α :=
  throw (c.path ++ ": " ++ problem)

private def Case.agrees (c : Case) (what : String) (agrees : Bool) : Except String Unit :=
  ensure agrees (c.path ++ ": the model has another " ++ what)

private def Case.get (c : Case) (key : String) : Except String Case :=
  match c.json.getObjVal? key with
  | .ok json => pure ⟨c.path ++ "." ++ key, json⟩
  | .error _ => c.fail ("no " ++ key)

private def Case.items (c : Case) (key : String) : Except String (List Case) := do
  let value ← c.get key
  let .ok items := value.json.getArr? | value.fail "not an array"
  return items.toList.map (⟨value.path, ·⟩)

/-- The cases of an array, which must have one, or the one case that an object is. -/
private def Case.list (c : Case) : Except String (List Case) := do
  let .ok items := c.json.getArr? | return [c]
  ensure (!items.isEmpty) (c.path ++ ": no case")
  return items.toList.zipIdx.map fun (json, i) ↦
    let name := (json.getObjVal? "name").bind (·.getStr?)
    ⟨s!"{c.path}[{i}]" ++ name.toOption.elim "" (" " ++ ·), json⟩

private def hexValue (c : Char) : Option Nat :=
  if c.isDigit then some (c.toNat - 48) else if 'a' ≤ c ∧ c ≤ 'f' then some (c.toNat - 87) else none

/-- The bytes that `0x` and two hex digits for each give. -/
private def hexBytes : List Char → Option (List UInt8)
  | ['0', 'x'] => some []
  | '0' :: 'x' :: high :: low :: rest => do
    let byte := UInt8.ofNat (16 * (← hexValue high) + (← hexValue low))
    return byte :: (← hexBytes ('0' :: 'x' :: rest))
  | _ => none

private def Case.text (c : Case) : Except String String :=
  c.json.getStr?.mapError (c.path ++ ": " ++ ·)

/-- A number: decimal digits, or its big-endian bytes. -/
private def Case.number (c : Case) : Except String Nat := do
  let text ← c.text
  let some n := text.toNat? <|> (hexBytes text.toList).map readBE | c.fail "not a number"
  return n

private def Case.nat (c : Case) (key : String) : Except String Nat := do (← c.get key).number

private def Case.nats (c : Case) (key : String) : Except String (List Nat) := do
  (← c.items key).mapM Case.number

private def Case.bytes (c : Case) (key : String) : Except String (List UInt8) := do
  let value ← c.get key
  let some bytes := hexBytes (← value.text).toList | value.fail "not a byte string"
  return bytes

private def Case.bool (c : Case) (key : String) : Except String Bool := do
  let value ← c.get key
  let .ok bool := value.json.getBool? | value.fail "not a Boolean"
  return bool

private def Case.fallbackKeys (c : Case) : Except String (List Hash) := do
  (← c.items "keys").mapM fun key ↦ return compressedKey (← key.nat "ck_prefix") (← key.nat "ck_x")

private def chainDomain (c : Case) : Except String Unit := do
  c.agrees "preimage" (Encoding.chainDomainPreimage (← c.nat "l1_chain_id") (← c.nat "l2_chain_id")
    (← c.nat "inbox") (← c.nat "generation") == (← c.bytes "preimage"))
  c.agrees "chain id"
    (Encoding.cometChainId (← c.nat "chain_domain") == (← (← c.get "chain_id").text))

private def extraDataBytes (c : Case) : Except String Unit := do
  let x : ExtraData := ⟨← c.nat "generation", ← c.nat "anchor_number", ← c.nat "miss_bitmap"⟩
  let bytes ← c.bytes "extra_data"
  c.agrees "encoding" (encodeExtraData x == bytes)
  c.agrees "decoding" (decodeExtraData bytes == some x)

private def extraData (c : Case) : Except String Unit := do
  extraDataBytes c
  c.agrees "calldata" ((decodeExtraData (← c.bytes "extra_data")).map onBlockStartCalldata ==
    some (← c.bytes "on_block_start_calldata"))

private def missedSeats (c : Case) : Except String Unit := do
  let bitmap ← c.nat "miss_bitmap"
  c.agrees "bitmap" (seatBitmap (← c.nats "seats") == bitmap)
  c.agrees "decoding" ((decodeExtraData (← c.bytes "extra_data")).map (·.missBitmap) == some bitmap)

/-- A first block has no LastCommit, so none of the listed flags counts. -/
private def missBitmapCase (c : Case) : Except String Unit := do
  let first ← c.bool "first_block_of_generation"
  let voters ← (← c.items "validators").mapM fun v ↦
    return (← v.nat "ck_addr", ← v.nat "block_id_flag", ← v.nat "key_seat_word")
  let flags := if first then [] else voters.map (·.2.1)
  let word := fun address ↦ ((voters.find? (·.1 == address)).map (·.2.2)).getD 0
  c.agrees "bitmap" (missBitmap first (voters.map (·.1)) flags word == some (← c.nat "miss_bitmap"))

private def decompression (c : Case) : Except String Unit := do
  let key ← c.bytes "public_key"
  c.agrees "verdict" ((key.length == 33 && validKey curveRules (readBE key)) == (← c.bool "valid"))

private def acceptedKeys (c : Case) : Except String Unit := do
  let keys ← c.fallbackKeys
  c.agrees "verdict" (validFallbackKeys curveRules keys)
  c.agrees "preimage" (fallbackKeysPreimage keys == (← c.bytes "preimage"))

private def recordWord (c : Case) : Except String Unit := do
  let (ckPrefix, power) := (← c.nat "ck_prefix", ← c.nat "power")
  let seat := packSnapshotSeat ckPrefix generatorX power
  c.agrees "word" (seat.packed == (← c.nat "word"))
  c.agrees "decoding" (decodeSeat seat == some ⟨compressedKey ckPrefix generatorX, power⟩)

/-- Compares an event with `log` of its indexed topics and its data word. -/
private def event (log : List Nat → Nat → List Hash × List UInt8) (c : Case) :
    Except String Unit := do
  let (indexed, data) := (← c.nats "indexed_topics", ← c.bytes "data")
  c.agrees "event" (log indexed (readBE data) == ((← c.nat "topic0") :: indexed, data))

/-- Compares calldata with `encode` of its argument words. -/
private def calldata (encode : List Nat → List UInt8) (c : Case) : Except String Unit := do
  let data ← c.bytes "calldata"
  let arguments := (List.range ((data.length - 4) / 32)).map fun i ↦
    readBE ((data.drop (4 + 32 * i)).take 32)
  c.agrees "calldata" (encode arguments == data)

/-- Where the file has cases that the model answers, and how to compare one. -/
private def sections : List (List String × (Case → Except String Unit)) := [
  (["chain_domains"], chainDomain),
  (["extra_data"], extraData),
  (["appendix_a_examples", "enc_a_10_f"], extraDataBytes),
  (["appendix_a_examples", "enc_a_10_h"], extraDataBytes),
  (["appendix_a_examples", "enc_a_10c_a"], missedSeats),
  (["appendix_a_examples", "enc_a_10c_b"], missedSeats),
  (["appendix_a_examples", "enc_a_10d_a"], calldata fun a ↦
    onBlockStartCalldata ⟨a.getD 0 0, 0, a.getD 1 0⟩),
  (["miss_bitmap", "cases"], missBitmapCase),
  (["key_decompression"], decompression),
  (["fallback_keys", "accepted"], acceptedKeys),
  (["fallback_keys", "rejected"], fun c ↦ do
    c.agrees "verdict" (!validFallbackKeys curveRules (← c.fallbackKeys))),
  (["appendix_a_examples", "enc_a_36a_a"], acceptedKeys),
  (["appendix_a_examples", "enc_a_36a_b"], acceptedKeys),
  (["packed_words", "staking_record_word2"], recordWord),
  (["staking_layout", "record_word2"], recordWord),
  (["packed_words", "staking_key_seat"], fun c ↦ do
    c.agrees "seat" (liveSeat (← c.nat "word") == some (← c.nat "seat"))),
  (["cuts", "table"], fun c ↦ do
    c.agrees "preimage" (Encoding.cutLeafPreimage (← c.nat "height") (← c.nat "block_hash")
      (← c.nat "comet_hash") == (← c.bytes "preimage"))),
  (["cuts", "cut_hashes"], fun c ↦ do
    c.agrees "preimage" (Encoding.packedCutLeaves (← c.nats "leaves") == (← c.bytes "preimage"))),
  (["governance_abi", "set_min_stake"], calldata fun a ↦ Encoding.setMinStakeCalldata (a.getD 0 0)),
  (["governance_abi", "set_key_allowed"], calldata fun a ↦
    Encoding.setKeyAllowedCalldata (a.getD 0 0) (a.getD 1 0 == 1)),
  (["governance_events", "min_stake_updated"], event fun _ data ↦ Encoding.minStakeUpdatedLog data),
  (["governance_events", "key_allowed_set"], event fun indexed data ↦
    Encoding.keyAllowedSetLog (indexed.getD 0 0) (data == 1))]

/-- The number of cases of the document, if the model agrees with each. -/
def check (text : String) : Except String Nat := do
  let document : Case := ⟨"", ← Lean.Json.parse text⟩
  let mut count := 0
  for (path, compare) in sections do
    for c in ← (← path.foldlM Case.get document).list do
      compare c
      count := count + 1
  return count

end Etna.Vectors.SharedVectors
