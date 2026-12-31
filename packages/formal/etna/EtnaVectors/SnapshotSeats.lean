import EtnaVectors.Json
import EtnaVectors.Keys

/-! `snapshot_seats.json`: the two storage words of a snapshot seat record (STOR-B-21,
STOR-B-23, STOR-B-24) and the candidate member list that 128 records give (COMM-4.3-3,
COMM-4.3-4, COMM-4.3-8, STOR-B-21a). Records are packed by `PerBlockCommittee.packSnapshotSeat`
or given as raw words, decoded by `decodeSeat`, and judged by `candidateMembers` with ENC-A-48's
curve check. -/
namespace Etna.Vectors.SnapshotSeats
open Etna.Design PerBlockCommittee Keys

def renderSeat (seat : SnapshotSeat) : JVal :=
  if seat = default then
    jObj [("empty", jBool true), ("fits", jBool true), ("ckPrefix", jNull), ("ckX", jNull),
      ("power", jNull)]
  else match decodeSeat seat with
    | some member =>
      jObj [("empty", jBool false), ("fits", jBool true),
        ("ckPrefix", jNat (member.key / limit256)), ("ckX", jUint 32 (member.key % limit256)),
        ("power", jUint 8 member.power)]
    | none =>
      jObj [("empty", jBool false), ("fits", jBool false), ("ckPrefix", jNull), ("ckX", jNull),
        ("power", jNull)]

def recordCase (name : String) (seat : SnapshotSeat) : Except String JVal := do
  ensure (seat.ckX < limit256 && seat.packed < limit256)
    ("snapshot_seats " ++ name ++ ": a record word exceeds 256 bits")
  pure (jObj [("id", jStr name), ("rules", jStrs ["STOR-B-21", "STOR-B-21a", "STOR-B-23", "STOR-B-24"]),
    ("word1", jUint 32 seat.ckX), ("word2", jUint 32 seat.packed), ("expect", renderSeat seat)])

/-- A record packed from fields that fit STOR-B-24's widths; it must decode to them. -/
def packedCase (name : String) (ckPrefix x power : Nat) : Except String JVal := do
  let seat := packSnapshotSeat ckPrefix x power
  ensure (decide (decodeSeat seat = some ⟨compressedKey ckPrefix x, power⟩))
    ("snapshot_seats " ++ name ++ ": the packed fields do not decode back")
  recordCase name seat

/-- COMM-4.3-3, COMM-4.3-4, COMM-4.3-8 and STOR-B-21a read from their text: what makes the
records' candidate unusable. -/
def rejections (records : List SnapshotSeat) : List String :=
  let used := records.filter (· != default)
  let members := (used.filter (·.packed < 2^72)).map fun seat ↦
    (compressedKey (seat.packed % 2^8) seat.ckX, seat.packed / 2^8)
  (if used.all (·.packed < 2^72) then [] else ["width"]) ++
  (if used.isEmpty then ["empty"] else []) ++
  (if members.all (·.2 != 0) then [] else ["zero-power"]) ++
  (if members.all (validKey curveRules ·.1) then [] else ["invalid-key"]) ++
  (if (members.map (·.1)).Nodup then [] else ["duplicate-key"]) ++
  (if (members.map (·.2)).sum ≤ maxPower then [] else ["power-sum"])

/-- The 128 records, all zero except the listed seats. -/
def snapshotCase (name : String) (stored : List (Nat × SnapshotSeat)) :
    Except String JVal := do
  let records := (List.range seatCount).map fun s ↦ (stored.lookup s).getD default
  let reasons := rejections records
  ensure (stored.all fun (s, seat) ↦ s < seatCount && seat != default && seat.ckX < limit256 &&
      seat.packed < limit256)
    ("snapshot_seats " ++ name ++ ": a listed record is out of range, zero or wider than a word")
  let members := candidateMembers curveRules records
  ensure (members.isSome == reasons.isEmpty)
    ("snapshot_seats " ++ name ++ ": candidateMembers disagrees with COMM-4.3-8")
  pure (jObj [
    ("id", jStr name),
    ("rules", jStrs ["COMM-4.3-3", "COMM-4.3-4", "COMM-4.3-8", "STOR-B-21", "STOR-B-21a"]),
    ("records", jArr (stored.map fun (s, seat) ↦
      jRow [jNat s, jUint 32 seat.ckX, jUint 32 seat.packed])),
    ("expect", jObj [
      ("valid", jBool members.isSome), ("reasons", jStrs reasons),
      ("members", match members with
        | some list => jArr (list.map fun m ↦ jRow [jUint 33 m.key, jUint 8 m.power])
        | none => jNull)])])

/-- A record holding key i of `validKeyAt` with `power`. -/
def seatOf (i power : Nat) : SnapshotSeat :=
  packSnapshotSeat (validKeyAt i / limit256) (validKeyAt i % limit256) power

/-- A record holding the generator G (prefix 2) or its negation (prefix 3) with `power`. Their
private keys are 1 and n − 1, so a consumer can register them. -/
def generatorSeat (ckPrefix power : Nat) : SnapshotSeat :=
  packSnapshotSeat ckPrefix generatorX power

def file : Except String String := do
  ensure keysChecked "snapshot_seats: the key material fails its own checks"
  let records ← [
    packedCase "pack-prefix-2-power-1" 2 generatorX 1,
    packedCase "pack-prefix-3-max-power" 3 generatorX maxPower,
    packedCase "pack-uint64-max-power" 2 (fieldPrime - 1) (2^64 - 1),
    packedCase "pack-all-fields-max" 255 (2^256 - 1) (2^64 - 1),
    packedCase "pack-empty" 0 0 0,
    recordCase "word1-only" ⟨generatorX, 0⟩,
    recordCase "word2-only" ⟨0, 3 + 2^8 * 5⟩,
    recordCase "word2-bit-72" ⟨0, 2^72⟩,
    recordCase "word2-bit-255" ⟨generatorX, 2 + 2^8 + 2^255⟩].mapM id
  let snapshots ← [
    snapshotCase "one-member-seat-0" [(0, generatorSeat 2 1)],
    snapshotCase "one-member-seat-127" [(127, generatorSeat 3 1000)],
    snapshotCase "gap" [(0, seatOf 0 10), (5, seatOf 1 20), (127, seatOf 2 30)],
    snapshotCase "all-128-seats" ((List.range 128).map fun s ↦ (s, seatOf s (s + 1))),
    snapshotCase "same-x-both-parities" [(0, generatorSeat 2 1), (1, generatorSeat 3 1)],
    snapshotCase "power-at-max" [(0, generatorSeat 2 maxPower)],
    snapshotCase "power-sum-at-max"
      [(0, generatorSeat 2 (maxPower - 1)), (1, generatorSeat 3 1)],
    snapshotCase "power-sum-over-max" [(0, generatorSeat 2 maxPower), (1, generatorSeat 3 1)],
    snapshotCase "power-uint64-max" [(0, generatorSeat 2 (2^64 - 1))],
    snapshotCase "power-sum-wraps-uint64"
      [(0, generatorSeat 2 (2^63)), (1, generatorSeat 3 (2^63))],
    snapshotCase "no-members" [],
    snapshotCase "zero-power" [(0, seatOf 0 0)],
    snapshotCase "prefix-0" [(0, packSnapshotSeat 0 generatorX 1)],
    snapshotCase "prefix-4" [(0, packSnapshotSeat 4 generatorX 1)],
    snapshotCase "ckX-equals-p" [(0, packSnapshotSeat 2 fieldPrime 1)],
    snapshotCase "ckX-max" [(0, packSnapshotSeat 2 (2^256 - 1) 1)],
    snapshotCase "ckX-off-curve" [(0, packSnapshotSeat 2 5 1)],
    snapshotCase "word1-only" [(0, ⟨generatorX, 0⟩)],
    snapshotCase "word2-only" [(0, ⟨0, 2 + 2^8⟩)],
    snapshotCase "word2-bit-72" [(0, ⟨generatorX, 2 + 2^8 + 2^72⟩)],
    snapshotCase "word2-bit-255" [(0, ⟨generatorX, 2 + 2^8 + 2^255⟩)],
    snapshotCase "duplicate-key" [(0, seatOf 0 1), (1, seatOf 0 2)],
    snapshotCase "one-bad-member" [(0, seatOf 0 1), (64, packSnapshotSeat 2 5 1)]].mapM id
  pure (jObj [
    ("schema", jStr "etna-current-snapshot-seats-1"),
    ("model", jStr "Etna.Design.PerBlockCommittee.packSnapshotSeat, decodeSeat, candidateMembers, decompresses"),
    ("records", jArr records),
    ("snapshots", jArr snapshots)] 0 ++ "\n")

end Etna.Vectors.SnapshotSeats
