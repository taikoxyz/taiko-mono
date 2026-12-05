import EtnaModel.PerBlockCommittee

/-! Compressed secp256k1 keys for the snapshot and fallback-key vectors. The curve check is
ENC-A-48's, `PerBlockCommittee.decompresses`, so a key's validity is computed, never asserted. -/
namespace Etna.Vectors.Keys
open Etna.Design PerBlockCommittee

/-- The rules the vectors check keys with: ENC-A-48's curve check. No vector hashes. -/
def curveRules : Rules := ⟨decompresses, fun _ ↦ 0⟩

/-- The x-coordinates below 300 of points on the curve, ascending. -/
def curveXs : List Nat := (List.range 300).filter decompresses

/-- The x-coordinate of the curve's generator point G. -/
def generatorX : Nat := 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798

/-- The i-th key of an ascending list of distinct valid keys: the first 64 have prefix 0x02,
the next 64 prefix 0x03, each on the i-th curve x-coordinate. -/
def validKeyAt (i : Nat) : Hash :=
  compressedKey (2 + i / 64) (curveXs.getD (i % 64) 0)

/-- `count` distinct valid keys in strictly ascending order of their 33-byte value. The prefix
0x02 run takes up to 65 keys so that a 129-key list stays ascending. -/
def ascendingKeys (count : Nat) : List Hash :=
  if count ≤ 128 then (List.range count).map validKeyAt
  else ((List.range 65).map fun i ↦ compressedKey 2 (curveXs.getD i 0)) ++
    ((List.range (count - 65)).map fun i ↦ compressedKey 3 (curveXs.getD i 0))

/-- The generator's own checks on the key material: G is on the curve, x = 0 and x = 5 are
not, and the keys of `ascendingKeys` are valid, distinct and ascending. -/
def keysChecked : Bool :=
  decompresses generatorX && !decompresses 0 && !decompresses 5 && 65 < curveXs.length &&
    [1, 2, 64, 128, 129].all fun count ↦
      let keys := ascendingKeys count
      keys.length == count && keys.all (validKey curveRules) && decide (keys.Pairwise (· < ·))

end Etna.Vectors.Keys
