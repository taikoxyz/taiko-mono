import EtnaModel.Encoding

/-! Per-block validator selection and header miss accounting. The inputs are openings of
authenticated L1 and L2 state and of CometBFT's LastCommit. SEC1 point validation and the
Keccak fallback commitment are explicit adapters; the ABI preimage that commitment hashes, the
header field's encoding and the curve check the vectors use are defined here. -/
namespace Etna.Design.PerBlockCommittee

def seatCount : Nat := 128
def maxPower : Nat := (2^63 - 1) / 8
def forceFallback : Nat := limit256 - 1
def fieldPrime : Nat := 2^256 - 2^32 - 977

/-- A canonical compressed key's 33-byte big-endian value, including its prefix. -/
def compressedKey (ckPrefix x : Nat) : Hash := ckPrefix * limit256 + x

structure Rules where
  validPoint : Hash → Bool
  hashFallbackKeys : List Hash → Hash

def validKey (rules : Rules) (key : Hash) : Bool :=
  let ckPrefix := key / limit256
  (ckPrefix == 2 || ckPrefix == 3) && key % limit256 < fieldPrime && rules.validPoint key

/-- ENC-A-48's curve check on `ckPrefix ‖ ckX`, which `Rules.validPoint` abstracts: with
a = (ckX³ + 7) mod p, y0 = a^((p+1)/4) mod p must satisfy y0² ≡ a (mod p). Either parity then
recompresses exactly. The conformance vectors instantiate the adapter with it. -/
def decompresses (key : Hash) : Bool :=
  let a := ((key % limit256) ^ 3 + 7) % fieldPrime
  let y := Encoding.powMod a ((fieldPrime + 1) / 4) fieldPrime
  y * y % fieldPrime == a

/-- ENC-A-36a's preimage, `abi.encode(bytes32("ETNA_FALLBACK_KEYS_V1"), keys)` for a
`FallbackKey[]`: the tag, the array's offset 0x40, its length, then for each key its `ckPrefix`
and `ckX` words. -/
def fallbackKeysPreimage (keys : List Hash) : List UInt8 :=
  Encoding.tagWord "ETNA_FALLBACK_KEYS_V1" ++ Encoding.word 64 ++ Encoding.word keys.length ++
    keys.flatMap fun key ↦ Encoding.word (key / limit256) ++ Encoding.word key

structure Member where
  key : Hash
  power : Nat
  deriving DecidableEq, Repr

/-- The two words read at T + 3 + 2s and T + 4 + 2s. -/
structure SnapshotSeat where
  ckX : Nat := 0
  packed : Nat := 0
  deriving DecidableEq, Repr, Inhabited

/-- Pack fields that already fit the storage widths in STOR-B-21. -/
def packSnapshotSeat (ckPrefix x power : Nat) : SnapshotSeat := ⟨x, ckPrefix + 2^8 * power⟩

structure Snapshot where
  heightWord : Nat
  totalStake : Nat
  seats : List SnapshotSeat
  deriving DecidableEq, Repr

def decodeSeat (seat : SnapshotSeat) : Option Member :=
  if seat.ckX < limit256 ∧ seat.packed < 2^72 then
    some ⟨compressedKey (seat.packed % 2^8) seat.ckX, seat.packed / 2^8⟩
  else none

def validMembers (rules : Rules) (members : List Member) : Bool :=
  decide (members ≠ [] ∧ members.length ≤ seatCount ∧
    (members.map Member.key).Nodup ∧ (members.map Member.power).sum ≤ maxPower) &&
    members.all (fun m ↦ m.power != 0 && validKey rules m.key)

def candidateMembers (rules : Rules) (seats : List SnapshotSeat) : Option (List Member) := do
  if seats.length ≠ seatCount then none else do
    let members ← (seats.filter (· != default)).mapM decodeSeat
    if validMembers rules members then some members else none

def usableCandidate (rules : Rules) (height threshold : Nat) (snapshot : Snapshot) :
    Option (List Member) :=
  if threshold ≠ forceFallback ∧ snapshot.heightWord = height ∧
      threshold ≤ snapshot.totalStake ∧ snapshot.totalStake < limit256 then
    candidateMembers rules snapshot.seats
  else none

def validFallbackKeys (rules : Rules) (keys : List Hash) : Bool :=
  decide (keys ≠ [] ∧ keys.length ≤ seatCount ∧ keys.Pairwise (· < ·)) &&
    keys.all (validKey rules)

def fallback (rules : Rules) (expectedHash : Hash) (keys : List Hash) : Option (List Member) :=
  if expectedHash < limit256 ∧ rules.hashFallbackKeys keys = expectedHash ∧
      validFallbackKeys rules keys then
    some (keys.map (fun key ↦ ⟨key, 1⟩))
  else none

/-- The adapter is appendix A's fallbackKeysHash: `keccak` applied to the ENC-A-36a preimage. -/
def Rules.HashesFallbackPreimage (rules : Rules) (keccak : List UInt8 → Hash) : Prop :=
  ∀ keys, rules.hashFallbackKeys keys = keccak (fallbackKeysPreimage keys)

/-- The only two words of the authenticated anchor used in validator derivation. -/
structure Anchor where
  minTotalStake : Nat
  fallbackKeysHash : Hash
  deriving DecidableEq, Repr

/-- The decision in block H for the set signing H+2. It opens the fallback commitment when used. -/
def decision (rules : Rules) (height : Nat) (snapshot : Snapshot) (anchor : Anchor)
    (fallbackKeys : List Hash) : Option (List Member) :=
  if height < limit48 ∧ anchor.minTotalStake < limit256 ∧
      anchor.fallbackKeysHash < limit256 then
    match usableCandidate rules height anchor.minTotalStake snapshot with
    | some members => some members
    | none => fallback rules anchor.fallbackKeysHash fallbackKeys
  else none

/-- The decoded slot 282 word copied into word five of the generation origin. -/
structure GenerationTiming where
  forcedInclusionDelay : Nat
  maxAnchorAge : Nat
  deriving DecidableEq, Repr

def GenerationTiming.fitsStorage (timing : GenerationTiming) : Bool :=
  decide (timing.forcedInclusionDelay < limit48 ∧ timing.maxAnchorAge < limit48)

structure GenerationOrigin where
  height : Nat
  l1Block : Nat
  timestamp : Nat
  fallbackKeysHash : Hash
  timing : GenerationTiming
  deriving DecidableEq, Repr

structure DecisionInput where
  snapshot : Snapshot
  anchor : Anchor
  fallbackKeys : List Hash
  deriving DecidableEq, Repr

/-- At a non-origin height, the lookup supplies the authenticated state and anchor of H-2. -/
def signingSet (rules : Rules) (origin : GenerationOrigin) (originKeys : List Hash)
    (inputAt : Nat → Option DecisionInput) (height : Nat) : Option (List Member) :=
  if height ≤ origin.height then none
  else if height ≤ origin.height + 2 then fallback rules origin.fallbackKeysHash originKeys
  else do
    let input ← inputAt (height - 2)
    decision rules (height - 2) input.snapshot input.anchor input.fallbackKeys

/-- The parent post-state word packs holdsSeat in its first byte and seat in its second. -/
def liveSeat (word : Nat) : Option Nat :=
  let seat := word / 2^8
  if word % 2^8 = 1 ∧ seat < seatCount then some seat else none

/-- Stock CometBFT `BLOCK_ID_FLAG_COMMIT` has numeric value 2. -/
def commitFlag : Nat := 2

def missingSeats (parentAddresses flags : List Nat) (liveWord : Nat → Nat) : List Nat :=
  (parentAddresses.zip flags).filterMap (fun (address, flag) ↦
    if flag = commitFlag then none else liveSeat (liveWord address))

def seatBitmap : List Nat → Nat
  | [] => 0
  | s :: seats => (2^s) ||| seatBitmap seats

/-- Addresses come from the parent's validators in stock set order. Flags come from an
authenticated LastCommit and are used in that same order. -/
def missBitmap (first : Bool) (parentAddresses flags : List Nat) (liveWord : Nat → Nat) :
    Option Nat :=
  if first then
    if flags.isEmpty then some 0 else none
  else if parentAddresses.length = flags.length then
    some (seatBitmap (missingSeats parentAddresses flags liveWord))
  else none

structure ExtraData where
  generation : Nat
  anchorNumber : Nat
  missBitmap : Nat
  deriving DecidableEq, Repr

/-- The fields fit uint48, uint48 and uint128 (ENC-A-10). -/
def ExtraData.fits (x : ExtraData) : Bool :=
  decide (x.generation < 2^48 ∧ x.anchorNumber < 2^48 ∧ x.missBitmap < 2^128)

/-- ENC-A-10: `0x64 || uint48_be(generation) || uint48_be(anchorNumber) ||
uint128_be(missBitmap)`, so bit s of missBitmap is bit s mod 8 of byte 28 − s / 8 (ENC-A-10c). -/
def encodeExtraData (x : ExtraData) : List UInt8 :=
  100 :: Encoding.bytesBE 6 x.generation ++ Encoding.bytesBE 6 x.anchorNumber ++
    Encoding.bytesBE 16 x.missBitmap

/-- The 29-byte execution header field in ENC-A-10, with the base-fee share fixed at 100. -/
def decodeExtraData : List UInt8 → Option ExtraData
  | 100 :: fields =>
    if fields.length = 28 then
      some ⟨Encoding.readBE (fields.take 6), Encoding.readBE ((fields.drop 6).take 6),
        Encoding.readBE (fields.drop 12)⟩
    else none
  | _ => none

/-- ENC-A-10d: `0xea987592 || abi.encode(uint48(generation), uint128(missBitmap))`, the
block-start call's 68 bytes of calldata, from the block's own header fields. -/
def onBlockStartCalldata (x : ExtraData) : List UInt8 :=
  [0xea, 0x98, 0x75, 0x92] ++ Encoding.word x.generation ++ Encoding.word x.missBitmap

end Etna.Design.PerBlockCommittee
