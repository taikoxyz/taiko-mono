import EtnaModel.Common

/-! Decoded L2 EtnaStaking transitions (§4.1, §4.2 and §4.4). Execution supplies the
caller, block context, cryptographic checks and token-call outcomes. Packed storage,
signature bytes, ERC-20 behavior and EVM system-call gas/receipt handling are external. -/
namespace Etna.Design.L2Staking

def noExit : Nat := limit48 - 1
def systemCaller : Nat := 2^160 - 2
def seatLimit : Nat := 128
def storeInterval : Nat := 128

structure Config where
  nMax : Nat
  /-- The deployment value. The live minimum is in State. -/
  minStake : Nat
  vpUnit : Nat
  missLimit : Nat
  missReleaseLimit : Nat
  missSlashBps : Nat
  withdrawalDelay : Nat
  slashBountyBps : Nat
  slashSink : Nat
  dao : Nat
  forfeitBps : Nat
  registrar : Nat := 0
  deriving DecidableEq, Repr

/-- Deployment constraints on the modeled parameters. The evidence window is a deployment
input expressed in L2 blocks. Token identity and its supply bound are external. -/
def Config.valid (c : Config) (unsettled evidenceWindow : Nat) : Bool :=
  decide (1 ≤ c.nMax ∧ c.nMax ≤ seatLimit ∧
    867361738 ≤ c.vpUnit ∧ c.vpUnit ≤ c.minStake ∧ c.minStake < limit256 ∧
    1 ≤ c.missLimit ∧ c.missLimit ≤ c.missReleaseLimit ∧ c.missReleaseLimit < 2^16 ∧
    0 < c.missSlashBps ∧ c.missSlashBps ≤ 10000 ∧
    unsettled + storeInterval + 1 + evidenceWindow ≤ c.withdrawalDelay ∧ c.slashBountyBps < 10000 ∧
    c.slashSink ≠ 0 ∧ 0 < c.forfeitBps ∧ c.forfeitBps ≤ 10000)

structure Key where
  ckAddr : Nat
  ckPrefix : Nat
  ckX : Nat
  deriving DecidableEq, Repr

structure Bond where
  key : Key
  owner : Nat
  effStake : Nat
  exitHeight : Nat := noExit
  forfeited : Bool := false
  seat : Option Nat := none
  deriving DecidableEq, Repr

def Bond.withdrawn (bond : Bond) : Bool := bond.owner == 0

structure LiveSeat where
  bondId : Nat
  misses : Nat
  deriving DecidableEq, Repr

structure SeatMember where
  ckPrefix : Nat
  ckX : Nat
  power : Nat
  deriving DecidableEq, Repr

/-- The stored snapshot view. The index is the seat number and `none` is an all-zero record. -/
structure Snapshot where
  height : Nat := 0
  totalStake : Nat := 0
  seats : List (Option SeatMember) := List.replicate seatLimit none
  lastFullStoreHeight : Nat := 0
  deriving DecidableEq, Repr

/-- `snapshot()`'s occupied entries with their seat numbers in ascending order. -/
def Snapshot.members (s : Snapshot) : List (Nat × SeatMember) :=
  s.seats.zipIdx.filterMap fun (record, index) ↦ record.map fun member ↦ (index, member)

/-- The width of a snapshot seat record's power field (appendix B). -/
def powerLimit : Nat := 2^64

/-- Every recorded power fits its field. Writing a wider one reverts (appendix B). -/
def Snapshot.fits (s : Snapshot) : Bool :=
  s.seats.all fun record ↦ record.all fun member ↦ decide (member.power < powerLimit)

structure State where
  config : Config
  /-- IDs are array indices. Withdrawal updates a bond in place and never removes its index. -/
  bonds : Array Bond := #[]
  seats : Array (Option LiveSeat)
  generation : Nat := 0
  snapshot : Snapshot := {}
  minStake : Nat := config.minStake
  allowedKeys : List Nat := []
  deriving DecidableEq, Repr

/-- Empty ledger for an already validated deployment. -/
def State.empty (config : Config) : State :=
  { config, seats := Array.replicate config.nMax none }

def keyAllowed (s : State) (ckAddr : Nat) : Bool := s.allowedKeys.contains ckAddr

def bondAt (s : State) (id : Nat) : Option Bond := s.bonds[id]?

/-- Decoded `bondForKey`. `some 0` is a registered key and `none` is `(false, 0)`. -/
def bondForKey (s : State) (ckAddr : Nat) : Option Nat :=
  s.bonds.findIdx? (fun bond ↦ bond.key.ckAddr == ckAddr)

/-- The live seat, including changes made by transactions in this block. -/
def seatOfBond (s : State) (id : Nat) : Option Nat := (bondAt s id).bind Bond.seat

def seatForKey (s : State) (ckAddr : Nat) : Option Nat :=
  (bondForKey s ckAddr).bind (seatOfBond s)

def liveSeat (s : State) (seat : Nat) : Option LiveSeat := s.seats[seat]?.join

/-- Decoded `bondInSeat`. Out-of-bounds and empty seats both read as `none`. -/
def bondInSeat (s : State) (seat : Nat) : Option Nat := (liveSeat s seat).map LiveSeat.bondId

def eligible (minStake : Nat) (bond : Bond) : Bool :=
  decide (bond.withdrawn = false ∧ bond.exitHeight = noExit ∧ minStake ≤ bond.effStake)

def writeBond (s : State) (id : Nat) (bond : Bond) : State :=
  { s with bonds := s.bonds.setIfInBounds id bond }

def writeSeat (s : State) (seat : Nat) (occupant : Option LiveSeat) : State :=
  { s with seats := s.seats.setIfInBounds seat occupant }

def releaseSeat (s : State) (id : Nat) (bond : Bond) : State :=
  let updated := writeBond s id { bond with seat := none }
  match bond.seat with
  | none => updated
  | some seat => writeSeat updated seat none

/-- The lowest vacancy receives a new occupant with zero misses. An existing occupant keeps
its own seat and counter. A full table fails the operation that needs a new seat. -/
def seatEligibleBond (s : State) (id : Nat) (bond : Bond) : Option State := do
  if eligible s.minStake bond && bond.seat.isNone then
    if s.config.registrar ≠ 0 ∧ keyAllowed s bond.key.ckAddr = false then none
    else
      let seat ← s.seats.findIdx? Option.isNone
      let updated := writeBond s id { bond with seat := some seat }
      pure (writeSeat updated seat (some ⟨id, 0⟩))
  else
    pure (writeBond s id bond)

def roundedPenalty (balance bps : Nat) : Nat := (balance * bps + 9999) / 10000

/-- Decoded canonical vote block identity. Absent hashes are empty byte strings.
A present zero is a 32-byte all-zero hash. Nil has two absent hashes and total zero. -/
structure VoteBlockId where
  blockHash : Option Hash
  partsTotal : Nat
  partsHash : Option Hash
  deriving DecidableEq, Repr

structure Vote where
  kind : Nat
  height : Nat
  round : Nat
  blockId : VoteBlockId
  timestampSeconds : Int
  timestampNanos : Int
  deriving DecidableEq, Repr

inductive Transfer where
  | receive (payer amount : Nat)
  | pay (to amount : Nat)
  deriving DecidableEq, Repr

/-- External execution adapters fixed by the deployment. Registration checks canonical
key decoding, ckAddr derivation and owner-bound PoP. Vote recovery uses this deployment's
domain and checks the vote's other field widths, canonical sign bytes and signature encoding.
Token validation covers every requested transfer of the configured L2 TAIKO token and
returns false if the transaction must revert. -/
structure Adapters where
  registerOK : Nat → Key → Hash → Bool
  recoverVote : Nat → Vote → Hash → Option Nat
  transfersOK : List Transfer → Bool

structure Context where
  height : Nat
  timestamp : Nat
  caller : Nat
  entered : Bool := false
  deriving DecidableEq, Repr

inductive Action where
  | register (key : Key) (amount : Nat) (pop : Hash)
  | topUp (bondId amount : Nat)
  | requestExit (bondId : Nat)
  | withdraw (bondId to : Nat)
  | slashDoubleSign (generation : Nat) (a b : Vote) (sigA sigB : Hash)
  | forfeit (bondId : Nat) (incidentId : Hash) (validUntil : Nat)
  | setMinStake (value : Nat)
  | setKeyAllowed (ckAddr : Nat) (allowed : Bool)
  deriving DecidableEq, Repr

structure Forfeiture where
  bondId : Nat
  incidentId : Hash
  balanceBefore : Nat
  penalty : Nat
  deriving DecidableEq, Repr

inductive MinStakeEvent where
  | minStakeUpdated (value : Nat)
  | seatReleased (bondId seat : Nat)
  deriving DecidableEq, Repr

structure Result where
  state : State
  transfers : List Transfer := []
  registeredId : Option Nat := none
  forfeiture : Option Forfeiture := none
  minStakeEvents : List MinStakeEvent := []
  keyAllowedSet : Option (Nat × Bool) := none
  deriving DecidableEq, Repr

/-- Genesis writes the same minimum as the initializer but emits no event. -/
def initializeStaking (config : Config) (genesis : Bool) : Option Result :=
  if config.vpUnit ≤ config.minStake ∧ config.minStake < limit256 then
    some {
      state := State.empty config
      minStakeEvents := if genesis then [] else [.minStakeUpdated config.minStake] }
  else none

def trimBond (value : Nat) (bond : Bond) : Bond :=
  if bond.effStake < value then { bond with seat := none } else bond

def belowMinimum (s : State) (value : Nat) (id : Nat) : Bool :=
  (bondAt s id).any fun bond ↦ decide (bond.effStake < value)

/-- The two ledger views change atomically. Events enumerate the old seats in seat order. -/
def applyMinimum (s : State) (value : Nat) : Result :=
  let releases := (List.range s.config.nMax).filterMap fun seat ↦ do
    let id ← bondInSeat s seat
    if belowMinimum s value id then some (.seatReleased id seat : MinStakeEvent) else none
  { state := { s with
      minStake := value
      bonds := s.bonds.map (trimBond value)
      seats := s.seats.map fun slot ↦ slot.filter fun live ↦ !belowMinimum s value live.bondId }
    minStakeEvents := .minStakeUpdated value :: releases }

/-- Match the complete vote identities, and the recovered signer to the bond registered with its
key. The height and the round lie in the ranges of STAKE-4.1-32. The votes may use a historical
generation and need no committee membership proof. -/
def doubleSign (s : State) (adapters : Adapters) (generation : Nat) (a b : Vote)
    (sigA sigB : Hash) : Option Nat :=
  if (a.kind = 1 ∨ a.kind = 2) ∧ a.kind = b.kind ∧ a.height = b.height ∧
      a.round = b.round ∧ 0 < a.height ∧ a.height < 2^63 ∧ a.round < 2^31 ∧
      generation < limit48 ∧ generation ≤ s.generation ∧ a.blockId ≠ b.blockId then
    match adapters.recoverVote generation a sigA, adapters.recoverVote generation b sigB with
    | some x, some y => if x ≠ 0 ∧ x = y then bondForKey s x else none
    | _, _ => none
  else none

def transact (s : State) (adapters : Adapters) (ctx : Context) : Action → Option Result
  | .setKeyAllowed ckAddr allowed =>
      if s.config.registrar ≠ 0 ∧ ctx.caller = s.config.registrar then
        let others := s.allowedKeys.filter (· != ckAddr)
        some {
          state := { s with allowedKeys := if allowed then ckAddr :: others else others }
          keyAllowedSet := some (ckAddr, allowed) }
      else none
  | .setMinStake value =>
      if ctx.caller = s.config.dao ∧ s.config.vpUnit ≤ value ∧ value < limit256 then
        some (applyMinimum s value)
      else none
  | .register key amount pop => do
      let id := s.bonds.size
      if ctx.caller == 0 || amount < s.minStake || limit256 ≤ amount || limit256 ≤ id ||
          (bondForKey s key.ckAddr).isSome || !adapters.registerOK ctx.caller key pop then none
      else
        let bond := { key, owner := ctx.caller, effStake := amount : Bond }
        let updated ← seatEligibleBond { s with bonds := s.bonds.push bond } id bond
        pure {
          state := updated
          transfers := [.receive ctx.caller amount]
          registeredId := some id }
  | .topUp id amount => do
      let bond ← bondAt s id
      let balance := bond.effStake + amount
      if ctx.caller = bond.owner ∧ bond.withdrawn = false ∧ bond.exitHeight = noExit ∧
          0 < amount ∧ balance < limit256 then
        let updated ← seatEligibleBond s id { bond with effStake := balance }
        pure { state := updated, transfers := [.receive ctx.caller amount] }
      else none
  | .requestExit id => do
      let bond ← bondAt s id
      if ctx.caller = bond.owner ∧ bond.withdrawn = false ∧ bond.exitHeight = noExit ∧
          ctx.height < noExit then
        pure { state := releaseSeat s id { bond with exitHeight := ctx.height } }
      else none
  | .withdraw id recipient => do
      let bond ← bondAt s id
      if bond.withdrawn = false ∧ bond.exitHeight ≠ noExit ∧
          bond.exitHeight + s.config.withdrawalDelay ≤ ctx.height ∧
          (bond.effStake = 0 ∨ ctx.caller = bond.owner) then
        let updated := writeBond s id { bond with owner := 0, effStake := 0 }
        let transfers := if bond.effStake = 0 then [] else [.pay recipient bond.effStake]
        pure { state := updated, transfers }
      else none
  | .slashDoubleSign generation a b sigA sigB => do
      let id ← doubleSign s adapters generation a b sigA sigB
      let bond ← bondAt s id
      if bond.withdrawn = false ∧ 0 < bond.effStake then
        let bounty := bond.effStake * s.config.slashBountyBps / 10000
        let updated := releaseSeat s id
          { bond with effStake := 0, exitHeight := min bond.exitHeight ctx.height }
        let reward := if bounty = 0 then [] else [.pay ctx.caller bounty]
        pure { state := updated,
               transfers := reward ++ [.pay s.config.slashSink (bond.effStake - bounty)] }
      else none
  | .forfeit id incidentId validUntil => do
      let bond ← bondAt s id
      if ctx.caller = s.config.dao ∧ bond.withdrawn = false ∧ bond.forfeited = false ∧
          ctx.timestamp ≤ validUntil ∧ 0 < bond.effStake then
        let penalty := roundedPenalty bond.effStake s.config.forfeitBps
        let updated := releaseSeat s id { bond with
          effStake := bond.effStake - penalty
          exitHeight := min bond.exitHeight ctx.height
          forfeited := true }
        pure {
          state := updated
          transfers := [.pay s.config.slashSink penalty]
          forfeiture := some ⟨id, incidentId, bond.effStake, penalty⟩ }
      else none

/-- Successful transactions expose their effects atomically and preserve the snapshot and
stored generation. Failure is `none`, so the caller keeps the original state. -/
def execute (s : State) (adapters : Adapters) (ctx : Context)
    (action : Action) : Option Result := do
  if ctx.entered then none
  else
    let result ← transact s adapters ctx action
    if result.transfers.isEmpty || adapters.transfersOK result.transfers then
      let updated := { s with
        bonds := result.state.bonds
        seats := result.state.seats
        minStake := result.state.minStake
        allowedKeys := result.state.allowedKeys }
      pure { result with state := updated }
    else none

def countMiss (bitmap : Nat) (s : State) (seat : Nat) : State :=
  match liveSeat s seat with
  | none => s
  | some occupant =>
      let misses := if bitmap.testBit seat then occupant.misses + 1 else 0
      writeSeat s seat (some { occupant with misses })

def penalize (prior : State × List Transfer) (seat : Nat) : State × List Transfer :=
  let (s, transfers) := prior
  match liveSeat s seat with
  | none => prior
  | some occupant =>
      if occupant.misses = 0 || occupant.misses % s.config.missLimit != 0 then prior
      else
        match bondAt s occupant.bondId with
        | none => prior
        | some bond =>
            let penalty := roundedPenalty bond.effStake s.config.missSlashBps
            let bond := { bond with effStake := bond.effStake - penalty }
            let updated := if eligible s.minStake bond then
              writeBond s occupant.bondId bond
            else releaseSeat s occupant.bondId bond
            (updated, .pay s.config.slashSink penalty :: transfers)

def releaseMissedSeat (s : State) (seat : Nat) : State :=
  match liveSeat s seat with
  | some occupant =>
      if s.config.missReleaseLimit ≤ occupant.misses then
        match bondAt s occupant.bondId with
        | some bond => releaseSeat s occupant.bondId bond
        | none => s
      else s
  | none => s

/-- Record the live seats and pad the storage view to 128 records. -/
def buildSnapshot (s : State) (height : Nat) : Snapshot :=
  let count := min s.config.nMax seatLimit
  let bonds := (List.range count).map fun seat ↦
    (bondInSeat s seat).bind (bondAt s)
  let totalStake := (bonds.map fun bond ↦ (bond.map Bond.effStake).getD 0).sum
  let records := bonds.map fun bond ↦ bond.map fun member ↦
    ⟨member.key.ckPrefix, member.key.ckX, member.effStake / s.config.vpUnit⟩
  { height, totalStake, seats := records ++ List.replicate (seatLimit - count) none,
    lastFullStoreHeight := height }

/-- The old generation and the absolute L2 height determine whether a store is due.
A retry after a failed call leaves later boundaries unchanged (STAKE-4.2-7a). -/
def fullStoreDue (s : State) (height generation : Nat) : Bool :=
  decide (s.snapshot.lastFullStoreHeight = 0 ∨ generation ≠ s.generation ∨
    s.snapshot.lastFullStoreHeight / storeInterval < height / storeInterval)

def updateSnapshot (previous : Snapshot) (released : State) (height : Nat) (due : Bool) :
    Snapshot :=
  if due then buildSnapshot released height else { previous with height }

/-- The decoded system call over the parent's live seats. Count first, apply sink-only
penalties and release seats, then stamp the height. Only a full store copies the new records
and checks their power widths. `systemSucceeded` means the EL committed the staking code's
changes, including token calls and storage writes. -/
def blockStartTransition (s : State) (height caller generation missBitmap : Nat)
    (systemSucceeded : Bool) : Option Result :=
  if systemSucceeded && decide (caller = systemCaller ∧ height < limit48 ∧
      generation < limit48 ∧ missBitmap < 2^128) then
    let seats := List.range s.config.nMax
    let counted := seats.foldl (countMiss missBitmap) { s with generation }
    let (penalized, transfers) := seats.foldl penalize (counted, [])
    let released := seats.foldl releaseMissedSeat penalized
    let due := fullStoreDue s height generation
    let snapshot := updateSnapshot s.snapshot released height due
    if !due || snapshot.fits then
      some { state := { released with snapshot }, transfers := transfers.reverse }
    else none
  else none

/-- EL block-start failure is a no-op. The unchanged snapshot height is available to committee
selection even if later transactions change the live state. -/
def onBlockStart (s : State) (height caller generation missBitmap : Nat)
    (systemSucceeded : Bool) : State :=
  let transition := blockStartTransition s height caller generation missBitmap systemSucceeded
  (transition.map Result.state).getD s

/-- One call to the staking contract at an L2 height: the block start, or a transaction. -/
inductive Call where
  | blockStart (generation missBitmap : Nat) (systemSucceeded : Bool)
  | transaction (timestamp caller : Nat) (action : Action)
  deriving DecidableEq, Repr

/-- One call's effects. A call that reverts leaves the state as it was and moves no tokens. -/
def callResult (adapters : Adapters) (s : State) : Nat × Call → Result
  | (height, .blockStart generation missBitmap systemSucceeded) =>
    (blockStartTransition s height systemCaller generation missBitmap systemSucceeded).getD
      { state := s }
  | (height, .transaction timestamp caller action) =>
    (execute s adapters ⟨height, timestamp, caller, false⟩ action).getD { state := s }

def applyCall (adapters : Adapters) (s : State) (call : Nat × Call) : State :=
  (callResult adapters s call).state

def runCalls (adapters : Adapters) (s : State) (calls : List (Nat × Call)) : State :=
  calls.foldl (applyCall adapters) s

/-- The token transfers of a run of calls. A block start lists the penalty of each seat. The contract
pays their sum in one transfer. -/
def runTransfers (adapters : Adapters) : State → List (Nat × Call) → List Transfer
  | _, [] => []
  | s, call :: rest =>
    (callResult adapters s call).transfers ++ runTransfers adapters (applyCall adapters s call) rest

/-- The states the staking contract reaches from its empty ledger, by calls at any heights. -/
def Reachable (adapters : Adapters) (s : State) : Prop :=
  ∃ config calls, s = runCalls adapters (State.empty config) calls

/-- The tokens a list of transfers takes in. -/
def paidIn : List Transfer → Nat
  | [] => 0
  | .receive _ amount :: rest => amount + paidIn rest
  | .pay _ _ :: rest => paidIn rest

/-- The tokens a list of transfers pays out. -/
def paidOut : List Transfer → Nat
  | [] => 0
  | .pay _ amount :: rest => amount + paidOut rest
  | .receive _ _ :: rest => paidOut rest

/-- The principal of every issued bond. -/
def principal (s : State) : Nat := (s.bonds.toList.map Bond.effStake).sum

/-- The ways one call takes principal from bond `id`, which stands as `bond` in `s`, with the
balance each leaves and the transfers that the call makes. -/
inductive PrincipalLoss (adapters : Adapters) (s : State) (id : Nat) (bond : Bond) :
    Nat × Call → Nat → List Transfer → Prop
  /-- The bond's seat missed another signature, and its miss count reached a multiple of
  `missLimit` (STAKE-4.2-5, STAKE-4.2-6). The block start pays the penalty to `slashSink`, and
  pays nobody else. -/
  | missed {height generation missBitmap seat : Nat} {live : LiveSeat} {transfers : List Transfer} :
      liveSeat s seat = some live → live.bondId = id → missBitmap.testBit seat = true →
      (live.misses + 1) % s.config.missLimit = 0 →
      .pay s.config.slashSink (roundedPenalty bond.effStake s.config.missSlashBps) ∈ transfers →
      (∀ moved ∈ transfers, ∃ amount, moved = .pay s.config.slashSink amount) →
      PrincipalLoss adapters s id bond (height, .blockStart generation missBitmap true)
        (bond.effStake - roundedPenalty bond.effStake s.config.missSlashBps) transfers
  /-- The owner withdrew it after the delay, and all of it goes to the recipient that the owner
  named (STAKE-4.1-27). -/
  | withdrawn {height timestamp recipient : Nat} :
      bond.exitHeight ≠ noExit → bond.exitHeight + s.config.withdrawalDelay ≤ height →
      PrincipalLoss adapters s id bond
        (height, .transaction timestamp bond.owner (.withdraw id recipient)) 0
        [.pay recipient bond.effStake]
  /-- Its key signed two votes of one type, height and round with different block ids, one of which
  can be nil (STAKE-4.1-32). The caller gets `slashBountyBps` of the principal, rounded down, and
  `slashSink` the rest (STAKE-4.1-34). A bounty of zero is not paid. -/
  | doubleSigned {height timestamp caller generation : Nat} {a b : Vote} {sigA sigB : Hash} :
      doubleSign s adapters generation a b sigA sigB = some id →
      PrincipalLoss adapters s id bond
        (height, .transaction timestamp caller (.slashDoubleSign generation a b sigA sigB)) 0
        ((if bond.effStake * s.config.slashBountyBps / 10000 = 0 then []
          else [.pay caller (bond.effStake * s.config.slashBountyBps / 10000)]) ++
          [.pay s.config.slashSink
            (bond.effStake - bond.effStake * s.config.slashBountyBps / 10000)])
  /-- The DAO's one forfeiture of the bond, whose whole penalty goes to `slashSink`
  (FORF-4.4-9). -/
  | forfeited {height timestamp validUntil : Nat} {incidentId : Hash} :
      bond.forfeited = false → timestamp ≤ validUntil →
      PrincipalLoss adapters s id bond
        (height, .transaction timestamp s.config.dao (.forfeit id incidentId validUntil))
        (bond.effStake - roundedPenalty bond.effStake s.config.forfeitBps)
        [.pay s.config.slashSink (roundedPenalty bond.effStake s.config.forfeitBps)]

end Etna.Design.L2Staking
