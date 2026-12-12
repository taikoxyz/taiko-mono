import EtnaModel.PerBlockCommittee
import EtnaVectors.Json

/-! `miss_bitmap.json`: a block's `missBitmap` (CONS-3.4-7a) from the parent's validators in set
order, the `block_id_flag` of each in the block's LastCommit, and each one's key-to-seat word in
the parent's post-state (STOR-B-21, STOR-B-23, STOR-B-24). The bitmap comes from
`PerBlockCommittee.missBitmap`; its 16 bytes are `extraData[13..28]` (ENC-A-10c). -/
namespace Etna.Vectors.MissBitmap
open Etna.Design PerBlockCommittee

/-- The key-to-seat word with holdsSeat = 1 and seat `s`. -/
def seated (s : Nat) : Nat := 1 + 2^8 * s

/-- A distinct 20-byte validator address. -/
def address (i : Nat) : Nat := 0xa0 * 2^152 + i

/-- CONS-3.4-7a read from its text: the seats of the validators whose flag is not
BLOCK_ID_FLAG_COMMIT (2) and whose word has holdsSeat = 1, a seat below 128 and every bit from
bit 16 up zero. -/
def missedFromText (first : Bool) (voters : List (Nat × Nat × Nat)) : List Nat :=
  if first then [] else
    (List.range 128).filter fun s ↦ voters.any fun (_, flag, word) ↦
      flag != 2 && word % 2^8 == 1 && (word / 2^8) % 2^8 == s && word / 2^16 == 0

/-- One block: `voters` are the parent's validators in set order as (address, flag, word). -/
def entry (name : String) (first : Bool) (voters : List (Nat × Nat × Nat)) :
    Except String JVal := do
  let addresses := voters.map (·.1)
  ensure (decide addresses.Nodup && !(first && !voters.isEmpty) && voters.all fun (a, flag, word) ↦
      a < 2^160 && flag < 4 && word < limit256)
    ("miss_bitmap " ++ name ++ ": addresses repeat, a field is out of range, or a first block has a commit")
  let liveWord := fun a ↦ ((voters.map fun (a, _, word) ↦ (a, word)).lookup a).getD 0
  match missBitmap first addresses (voters.map (·.2.1)) liveWord with
  | none => throw ("miss_bitmap " ++ name ++ ": the model rejects the commit")
  | some bitmap =>
    ensure (bitmap < 2^128 && setBits 128 bitmap == missedFromText first voters)
      ("miss_bitmap " ++ name ++ ": missBitmap disagrees with CONS-3.4-7a")
    pure (jObj [
      ("id", jStr name),
      ("rules", jStrs ["CONS-3.4-7a", "ENC-A-10c", "STOR-B-21", "STOR-B-23", "STOR-B-24"]),
      ("firstBlock", jBool first),
      ("validators", jArr (voters.map fun (a, flag, word) ↦
        jRow [jUint 20 a, jNat flag, jUint 32 word])),
      ("expect", jObj [
        ("missBitmap", jUint 16 bitmap),
        ("missedSeats", jRow ((setBits 128 bitmap).map jNat))])])

def file : Except String String := do
  let cases ← [
    entry "first-block" true [],
    entry "all-commit" false [(address 0, 2, seated 0), (address 1, 2, seated 1), (address 2, 2, seated 2)],
    entry "seat-0-absent" false [(address 0, 1, seated 0), (address 1, 2, seated 1)],
    entry "seat-127-nil" false [(address 0, 2, seated 3), (address 1, 3, seated 127)],
    entry "unknown-flag-misses" false [(address 0, 0, seated 4), (address 1, 2, seated 5)],
    entry "all-128-absent" false ((List.range 128).map fun s ↦ (address s, 1, seated s)),
    entry "committed-seats-clear" false [(address 0, 2, seated 10), (address 1, 1, seated 11),
      (address 2, 2, seated 12), (address 3, 3, seated 13)],
    entry "shared-seat" false [(address 0, 2, seated 7), (address 1, 1, seated 7)],
    entry "words-without-a-seat" false [
      (address 0, 1, 0), (address 1, 1, 2^8 * 5), (address 2, 1, 2 + 2^8 * 5),
      (address 3, 1, seated 128), (address 4, 1, seated 255), (address 5, 1, seated 5 + 2^16),
      (address 6, 1, seated 5 + 2^255), (address 7, 1, seated 9)],
    entry "byte-boundary-seats" false [(address 0, 1, seated 7), (address 1, 1, seated 8),
      (address 2, 1, seated 120), (address 3, 1, seated 127)]].mapM id
  pure (jObj [
    ("schema", jStr "etna-current-miss-bitmap-1"),
    ("model", jStr "Etna.Design.PerBlockCommittee.missBitmap"),
    ("vectors", jArr cases)] 0 ++ "\n")

end Etna.Vectors.MissBitmap
