import EtnaModel.L2StakingProtocol
import EtnaVectors.Json

/-! `staking_traces.json`: random runs of the staking ledger, rejected calls included. After each
call the file says whether the model accepts it and gives a digest of each part of the ledger, so a
contract that replays the run must match each digest after every call. Seeds are fixed, so two runs
of the generator write the same bytes. -/
namespace Etna.Vectors.StakingTraces
open Design Design.L2Staking
open Encoding (bytesBE)

private def runs : Nat := 24
private def steps : Nat := 160

/-! Accounts and keys are small numbers. Accounts 1 to 5 stake, 6 has no tokens and 0 is the zero
address. -/

private def penniless : Nat := 6
private def sink : Nat := 7
private def dao : Nat := 8
private def registrar : Nat := 9
private def keyCount : Nat := 9

/-- The tokens that accounts 1 to 5 start with. -/
private def purse : Nat := 2^120

/-- A signature is its signer and the generation whose chain_id it covers. -/
private def signed (signer generation : Nat) : Nat := signer + 1000 * generation

private def adapters : Adapters where
  registerOK := fun caller key pop ↦ pop == signed key.ckAddr caller
  recoverVote := fun generation _ signature ↦
    if signature / 1000 = generation then some (signature % 1000) else none
  transfersOK := fun transfers ↦ transfers.all fun
    | .receive payer _ => payer != penniless
    | .pay recipient _ => recipient != 0

/-- SplitMix64. -/
private abbrev Random := StateM UInt64

private def below (n : Nat) : Random Nat := do
  let seed := (← get) + 0x9e3779b97f4a7c15
  set seed
  let z := (seed ^^^ (seed >>> 30)) * 0xbf58476d1ce4e5b9
  let z := (z ^^^ (z >>> 27)) * 0x94d049bb133111eb
  return (z ^^^ (z >>> 31)).toNat % n

private def pick (values : List Nat) : Random Nat := do
  return values.getD (← below values.length) 0

private def oneIn (n : Nat) : Random Bool := do return (← below n) = 0

/-- `usual`, but one time in `n` a value of `other`. -/
private def mostly (n usual : Nat) (other : Random Nat) : Random Nat := do
  if ← oneIn n then other else return usual

/-- A call for the model, and the bytes that the file gives after its height: the operation, the
caller and the arguments. -/
private structure Step where
  height : Nat
  call : Call
  bytes : List UInt8

private def encode (fields : List (Nat × Nat)) : List UInt8 :=
  fields.flatMap fun (width, value) ↦ bytesBE width value

private def timestamp (height : Nat) : Nat := 1000 + 2 * height

private def randomConfig : Random Config := do
  let vpUnit ← pick [867361738, 1000000000]
  let missLimit := (← below 3) + 1
  return {
    nMax := (← below 6) + 1
    minStake := vpUnit * (← pick [1, 3, 1000]) + (← below 3)
    vpUnit, missLimit
    missReleaseLimit := missLimit + (← below 5)
    missSlashBps := ← pick [1, 1000, 3333, 10000]
    withdrawalDelay := ← pick [5, 140, 300]
    slashBountyBps := ← pick [0, 1, 1000, 9999]
    slashSink := sink, dao
    forfeitBps := ← pick [1, 1000, 10000]
    registrar := ← pick [0, 0, registrar] }

/-- Stakes near the minimum and near a voting power of 2^64. -/
private def randomAmount (s : State) : Random Nat := do
  match ← below 8 with
  | 0 => return 0
  | 1 => return s.minStake - 1
  | 2 => return s.minStake
  | 3 => return s.config.vpUnit * (powerLimit - 1) + (← below 3)
  | 4 => return s.config.vpUnit * powerLimit + (← below 3)
  | _ => return s.minStake * (1 + (← below 4)) + (← below 12345)

/-- The values that the block hash, the part count and the parts hash of a vote take. A hash is one
more than its value, and 0 is an absent hash. -/
private def blockIds : List (List Nat) := [[0, 1, 12, 13], [0, 1, 2], [0, 22, 23]]

/-- The bytes of a vote for the block id `id`, and the vote. -/
private def voteOf (kind height round : Nat) (id : List Nat) (time : Nat) :
    List (Nat × Nat) × Vote :=
  let part (i : Nat) := id.getD i 0
  let hash (i : Nat) := if part i = 0 then none else some (part i - 1)
  ([(1, kind), (8, height), (4, round), (1, part 0), (1, part 1), (1, part 2)],
    ⟨kind, height, round, ⟨hash 0, part 1, hash 2⟩, time, time + 1⟩)

/-- A report of two votes by `signer`. One time in three it is valid if `signer` has a bond with
principal. Otherwise `flaw` breaks one more condition, and only that one. Two block ids that differ
do so in one part. -/
private def randomEvidence (s : State) (signer : Nat) : Random (List (Nat × Nat) × Action) := do
  let flaw ← below 15
  let generation ← if flaw = 0 then pure (s.generation + 1) else below (s.generation + 1)
  let covered := if flaw = 1 then generation + 1 else generation
  let other := if flaw = 2 then signer % keyCount + 1 else signer
  let kind ← if flaw = 3 then pick [0, 3] else pick [1, 2]
  let height ← if flaw = 4 then pick [0, 2^63] else pick [40, 40, 1, 2^63 - 1]
  let round ← if flaw = 5 then pure (2^31) else pick [0, 1, 2^31 - 1]
  let id ← blockIds.mapM pick
  let i ← below 3
  let changed ← pick ((blockIds.getD i []).filter (· ≠ id.getD i 0))
  let (first, a) := voteOf kind height round id 5
  let (second, b) := voteOf (if flaw = 6 then 3 - kind else kind)
    (if flaw = 7 then height ^^^ 2 else height) (if flaw = 8 then round ^^^ 2 else round)
    (if flaw = 9 then id else id.set i changed) 7
  return ([(1, generation), (1, covered), (1, signer)] ++ first ++ [(1, other)] ++ second,
    .slashDoubleSign generation a b (signed signer covered) (signed other covered))

/-- The first height at which a bond with its exit set can be withdrawn. -/
private def withdrawalHeight (s : State) (id : Nat) : Option Nat := do
  let bond ← bondAt s id
  if bond.exitHeight < noExit && 0 < bond.effStake then
    some (bond.exitHeight + s.config.withdrawalDelay)
  else none

private def transaction (s : State) (height : Nat) : Random Step := do
  -- In the last block of a withdrawal delay and in the next one, half the calls withdraw the bond.
  let ending := (List.range s.bonds.size).filter fun id ↦
    withdrawalHeight s id = some height || withdrawalHeight s id = some (height + 1)
  let withdraws := !ending.isEmpty && (← oneIn 2)
  let id ← if withdraws then pick ending
    else mostly 25 (← below (max 1 s.bonds.size)) (pure s.bonds.size)
  let bond := bondAt s id
  let stake := (bond.map Bond.effStake).getD s.config.minStake
  let anyone := do return (← below 6) + 1
  let owner ← mostly 10 ((bond.map Bond.owner).getD 0) anyone
  let someKey := do return (← below keyCount) + 1
  let make (operation caller : Nat) (arguments : List (Nat × Nat)) (action : Action) : Step :=
    ⟨height, .transaction (timestamp height) caller action,
      encode ([(1, operation), (1, caller)] ++ arguments)⟩
  let choice ← if withdraws then pure 13 else below 24
  match choice with
  | 0 | 1 | 2 | 3 | 4 | 5 =>
    let caller ← anyone
    let key ← someKey
    let amount ← randomAmount s
    let holder ← mostly 15 caller (pure 0)
    return make 1 caller [(1, key), (16, amount), (1, holder)]
      (.register ⟨key, 2, key⟩ amount (signed key holder))
  | 6 | 7 | 8 | 9 =>
    let amount ← mostly 2 (s.minStake - stake) (randomAmount s)
    return make 2 owner [(1, id), (16, amount)] (.topUp id amount)
  | 10 | 11 | 12 => return make 3 owner [(1, id)] (.requestExit id)
  | 13 | 14 | 15 =>
    let caller ← mostly 4 owner anyone
    let recipient ← mostly 12 owner (pure 0)
    return make 4 caller [(1, id), (1, recipient)] (.withdraw id recipient)
  | 16 | 17 | 18 =>
    -- Most evidence is against a bond that still holds principal, while there is one.
    let staked := (s.bonds.toList.filter (0 < ·.effStake)).map (·.key.ckAddr)
    let signer ← if staked.isEmpty then someKey else mostly 8 (← pick staked) someKey
    let (arguments, action) ← randomEvidence s signer
    return make 5 (← anyone) arguments action
  | 19 =>
    let caller ← mostly 10 dao anyone
    let validUntil := timestamp height - 1 + (← pick [0, 1, 6, 6])
    return make 6 caller [(1, id), (4, validUntil)] (.forfeit id 77 validUntil)
  | 20 | 21 =>
    let caller ← mostly 10 dao anyone
    let stake := (((bondInSeat s (← below s.config.nMax)).bind (bondAt s)).map
      Bond.effStake).getD stake
    let afterPenalty := stake - roundedPenalty stake s.config.missSlashBps
    let value ← pick [s.config.vpUnit - 1, s.config.vpUnit, s.config.minStake, stake, stake + 1,
      afterPenalty, afterPenalty, afterPenalty]
    return make 7 caller [(16, value)] (.setMinStake value)
  | _ =>
    let caller ← mostly 10 registrar anyone
    let key ← someKey
    let allowed := !(← oneIn 4)
    return make 8 caller [(1, key), (1, allowed.toNat)] (.setKeyAllowed key allowed)

/-- Often the last block of a withdrawal delay. -/
private def nextHeight (s : State) (height : Nat) : Random Nat := do
  let last := (List.range s.bonds.size).filterMap fun id ↦
    (withdrawalHeight s id).bind fun first ↦ if height + 1 < first then some (first - 1) else none
  if !last.isEmpty && (← oneIn 6) then pick last
  else return height + (← pick [1, 1, 1, 1, 1, 1, 1, 7, 100, 128, 139, 300])

/-- `absent` are the seats that miss in every block for a while. -/
private def blockStart (s : State) (height absent : Nat) : Random Step := do
  let generation ← mostly 20 s.generation (pick [s.generation - 1, s.generation + 1])
  let bitmap ← mostly 4 absent (below 256)
  return ⟨height, .blockStart generation bitmap true,
    encode [(1, 9), (1, 0), (1, generation), (1, bitmap)]⟩

/-- A polynomial in the words modulo the prime 2^32 − 5, so a change of one word alone shows unless
it is a multiple of that prime. -/
private def digest (words : List Nat) : Nat :=
  words.foldl (fun sum word ↦ (sum * 1000003 + word) % (2^32 - 5)) 0

/-- One more than the value, and 0 for none. -/
private def orZero (value : Option Nat) : Nat := value.elim 0 (· + 1)

/-- The number of a key of the run, and 0 for any other key. -/
private def keyNumber (ckPrefix ckX : Nat) : Nat :=
  if ckPrefix = 2 ∧ ckX ≤ keyCount then ckX else 0

private def bondWords (s : State) : List Nat :=
  s.bonds.size :: s.bonds.toList.flatMap fun bond ↦
    [bond.owner, keyNumber bond.key.ckPrefix bond.key.ckX, bond.effStake, bond.exitHeight,
      orZero bond.seat, bond.forfeited.toNat]

private def seatWords (s : State) : List Nat :=
  (List.range s.config.nMax).flatMap fun seat ↦
    [orZero (bondInSeat s seat), ((liveSeat s seat).map LiveSeat.misses).getD 0]

private def snapshotWords (s : State) : List Nat :=
  [s.minStake, s.generation, s.snapshot.height, s.snapshot.lastFullStoreHeight,
    s.snapshot.totalStake] ++
  s.snapshot.members.flatMap fun (seat, member) ↦
    [seat, keyNumber member.ckPrefix member.ckX, member.power]

private def keyWords (s : State) : List Nat :=
  (List.range keyCount).flatMap fun i ↦
    [orZero (bondForKey s (i + 1)), (keyAllowed s (i + 1)).toNat,
      L2StakingProtocol.liveSeatWord s (i + 1)]

/-- The balances of the ledger, then of accounts 1 to 7, after `transfers`. -/
private def balances (transfers : List Transfer) : List Nat :=
  (paidIn transfers - paidOut transfers) :: (List.range sink).map fun i ↦
    transfers.foldl (init := if i + 1 < penniless then purse else 0) fun balance transfer ↦
      match transfer with
      | .receive payer amount => if payer = i + 1 then balance - amount else balance
      | .pay recipient amount => if recipient = i + 1 then balance + amount else balance

private def accepts (s : State) (height : Nat) : Call → Bool
  | .blockStart generation bitmap ran =>
    (blockStartTransition s height systemCaller generation bitmap ran).isSome
  | .transaction time caller action =>
    (execute s adapters ⟨height, time, caller, false⟩ action).isSome

/-- A run as JSON, with the operations that it made and whether each was accepted. -/
private def run (name : Nat) : Random (JVal × List (Nat × Bool)) := do
  let config ← randomConfig
  let mut s := State.empty config
  let mut height := 1 + (← below 300)
  let mut absent ← below 64
  let mut transfers : List Transfer := []
  let mut bytes : List (List UInt8) := []
  let mut outcomes : List (Nat × Bool) := []
  for _ in List.range steps do
    if ← oneIn 12 then absent ← below 64
    let step ← if (← below 5) < 2 then do
        height ← nextHeight s height
        blockStart s height absent
      else transaction s height
    let accepted := accepts s step.height step.call
    let result := callResult adapters s (step.height, step.call)
    s := result.state
    transfers := transfers ++ result.transfers
    let digests := [bondWords s, seatWords s, snapshotWords s, keyWords s, balances transfers]
    bytes := (bytesBE 4 step.height ++ step.bytes ++ bytesBE 1 accepted.toNat ++
      digests.flatMap fun words ↦ bytesBE 4 (digest words)) :: bytes
    outcomes := ((step.bytes.headD 0).toNat, accepted) :: outcomes
  let field (key : String) (value : Nat) := (key, jNat value)
  return (jObj [
    ("id", jStr ("run-" ++ Nat.repr name)),
    ("config", jObj [field "nMax" config.nMax, field "minStake" config.minStake,
      field "vpUnit" config.vpUnit, field "missLimit" config.missLimit,
      field "missSlashBps" config.missSlashBps, field "missReleaseLimit" config.missReleaseLimit,
      field "withdrawalDelay" config.withdrawalDelay,
      field "slashBountyBps" config.slashBountyBps, field "forfeitBps" config.forfeitBps,
      field "registrar" config.registrar]),
    ("calls", jHex bytes.reverse.flatten)], outcomes)

def file : Except String String := do
  let results := (List.range runs).map fun name ↦
    ((run name).run (UInt64.ofNat (7919 * name + 12345))).1
  let outcomes := results.flatMap Prod.snd
  for operation in List.range 9 do
    for accepted in [true, false] do
      ensure (outcomes.contains (operation + 1, accepted))
        ("staking_traces: no call of operation " ++ Nat.repr (operation + 1) ++ " is " ++
          if accepted then "accepted" else "rejected")
  pure (jObj [("schema", jStr "etna-current-staking-traces-1"),
    ("runs", jArr (results.map Prod.fst))] 0 ++ "\n")

end Etna.Vectors.StakingTraces
