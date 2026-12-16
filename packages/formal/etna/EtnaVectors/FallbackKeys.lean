import EtnaVectors.Json
import EtnaVectors.Keys

/-! `fallback_keys.json`: fallback key lists, whether `setFallbackKeys` accepts them
(COMM-4.3-18, by `PerBlockCommittee.validFallbackKeys` with ENC-A-48's curve check), and for an
accepted list the exact ENC-A-36a preimage `PerBlockCommittee.fallbackKeysPreimage` gives.
A consumer hashes the preimage with keccak256 to get fallbackKeysHash. -/
namespace Etna.Vectors.FallbackKeys
open Etna.Design PerBlockCommittee Keys

/-- COMM-4.3-18 read from its text: what makes `setFallbackKeys` revert. -/
def rejections (keys : List Hash) : List String :=
  (if keys.isEmpty then ["empty"] else []) ++
  (if keys.length ≤ seatCount then [] else ["too-many"]) ++
  (if keys.Pairwise (· < ·) then [] else ["not-ascending"]) ++
  (if keys.all fun key ↦ (key / limit256 == 2 || key / limit256 == 3) &&
      key % limit256 < fieldPrime && decompresses key then [] else ["invalid-key"])

def entry (name : String) (keys : List Hash) : Except String JVal := do
  let reasons := rejections keys
  let valid := validFallbackKeys curveRules keys
  ensure (valid == reasons.isEmpty)
    ("fallback_keys " ++ name ++ ": validFallbackKeys disagrees with COMM-4.3-18")
  let preimage := fallbackKeysPreimage keys
  ensure (preimage.length == 32 * (3 + 2 * keys.length))
    ("fallback_keys " ++ name ++ ": the preimage is not 3 + 2n words")
  pure (jObj [
    ("id", jStr name), ("rules", jStrs ["ENC-A-36a", "COMM-4.3-18", "ENC-A-48"]),
    ("keys", jArr (keys.map (jUint 33))),
    ("expect", jObj [
      ("valid", jBool valid), ("reasons", jStrs reasons),
      ("preimage", if valid then jHex preimage else jNull)])])

def file : Except String String := do
  ensure keysChecked "fallback_keys: the key material fails its own checks"
  let cases ← [
    entry "one-key" [compressedKey 2 generatorX],
    entry "two-keys" (ascendingKeys 2),
    entry "same-x-both-parities" [compressedKey 2 generatorX, compressedKey 3 generatorX],
    entry "prefix-orders-first" [compressedKey 2 generatorX, compressedKey 3 (curveXs.getD 0 0)],
    entry "128-keys" (ascendingKeys 128),
    entry "129-keys" (ascendingKeys 129),
    entry "empty" [],
    entry "duplicate" [compressedKey 2 generatorX, compressedKey 2 generatorX],
    entry "descending" (ascendingKeys 2).reverse,
    entry "prefix-3-before-2" [compressedKey 3 (curveXs.getD 0 0), compressedKey 2 generatorX],
    entry "prefix-1" [compressedKey 1 generatorX],
    entry "prefix-4" [compressedKey 4 generatorX],
    entry "ckX-equals-p" [compressedKey 2 fieldPrime],
    entry "ckX-off-curve" [compressedKey 2 5],
    entry "one-bad-key" [compressedKey 2 (curveXs.getD 0 0), compressedKey 2 5,
      compressedKey 2 generatorX]].mapM id
  pure (jObj [
    ("schema", jStr "etna-current-fallback-keys-1"),
    ("model", jStr "Etna.Design.PerBlockCommittee.validFallbackKeys, fallbackKeysPreimage, decompresses"),
    ("vectors", jArr cases)] 0 ++ "\n")

end Etna.Vectors.FallbackKeys
