import EtnaModel.Funds
import EtnaVectors.Keys
import EtnaVectors.Traces

/-! `inbox_traces.json`: random runs of the L1 Inbox, rejected calls included. For each call the
file says whether the model accepts it, and gives a digest of each part of the state after an
accepted one, so a contract that replays the run must match each digest. -/
namespace Etna.Vectors.InboxTraces
open Design PerBlockCommittee L2StakingProtocol Keys Traces
open Encoding (bytesBE)

private def runs : Nat := 24
private def steps : Nat := 110

/-! Accounts and hashes are small numbers. The hash of a list is a digest of it. -/

private def owner : Nat := 1

/-- The keys that a run names by index: 129 valid ones in ascending order, then one for each way to
be invalid, then the generator. -/
private def keyList : List Hash :=
  let x := curveXs.getD 0 0
  ascendingKeys 129 ++ [compressedKey 0 x, compressedKey 1 x, compressedKey 4 x,
    compressedKey 258 x, compressedKey 2 fieldPrime, compressedKey 2 (fieldPrime + x),
    compressedKey 2 (2^256 - 1), compressedKey 2 5, compressedKey 3 5, compressedKey 2 generatorX]

private def keysOf (indexes : List Nat) : List Hash := indexes.map (keyList.getD · 0)

private def keyWords (keys : List Hash) : List Nat :=
  keys.length :: keys.flatMap fun key ↦ [key / limit256, key % limit256]

/-- Never 0, so that slot 255 of an uninitialized Inbox differs from every list. -/
private def keysId (keys : List Hash) : Hash := digest (keyWords keys) + 2^32

/-- `proven` is the hash of the one statement that the call's proof proves. -/
private def landRules (maxBatchBlocks : Nat) (proven : Hash) : Land.LandRules where
  cutLeaf := fun height elHash cometHash ↦ 2 * ((height * 2^64 + elHash) * 2^64 + cometHash) + 1
  cutHash := digest
  blobsHash := digest
  statementHash := fun st ↦ digest [st.generation, st.parent.height, st.parent.elHash,
    st.parent.cometHash, st.terminal.height, st.terminal.elHash, st.terminal.cometHash,
    st.lastStateRoot, st.referenceHash, st.blobsHash, st.cutHash]
  verifyProof := fun statement proof ↦ statement == proven && proof == [1]
  maxBatchBlocks := maxBatchBlocks

private structure World where
  inbox : Inbox
  /-- On a network that switches from Unzen a later call writes the start. -/
  switching : Bool
  startHeight : Nat
  maxBatchBlocks : Nat
  block : Nat
  time : Nat
  atStart : List SignalService.Saved := []
  nextHash : Nat := 1

/-- A call: the numbers that the file gives for it, and the state after it if it is accepted. -/
private structure Step where
  operation : Nat
  caller : Nat
  arguments : List Nat
  next : Option World

/-! ### Landing -/

private def randomLand (w : World) (late : Bool) : Random Step := do
  let inbox := w.inbox
  let c := inbox.checkpoint
  let start := inbox.generationStartHeight.getD 0
  let current := (inbox.landingAt c).getD ⟨c, 0, 0, 0, 0⟩
  let reach := fun height ↦ c + 1 - height ≤ w.maxBatchBlocks
  let recorded := (inbox.landings.map (·.height)).filter fun height ↦ height < c && reach height
  -- Half the calls have one flaw. A flaw from 20 up spoils the leaf at c, if (p, h) has one.
  let flaw ← if ← oneIn 2 then pure 0 else below 25
  let parents := recorded.filter (start ≤ ·)
  let mut p ← if !parents.isEmpty && (20 ≤ flaw || (← oneIn 2)) then pick parents else pure c
  if flaw = 1 then
    let older := recorded.filter (· < start)
    p ← if older.isEmpty then pure (start - 1) else pick older
  if flaw = 2 then
    let gaps := ((List.range 12).map (c - 1 - ·)).filter fun height ↦
      start ≤ height && height < c && (inbox.landingAt height).isNone && reach height
    p ← if gaps.isEmpty then pure p else pick gaps
  let top := max (c + 1) (min (p + w.maxBatchBlocks) (limit48 - 1))
  let mut h ← pick [c + 1, top, c + 1 + (← below (top - c)), c + 1 + (← below (min 6 (top - c)))]
  if flaw = 3 then h ← pick [c, c, c - 1, start, 0]
  if flaw = 4 then (p, h) := (c + 1, c + 2)
  if flaw = 5 then h := p + w.maxBatchBlocks + 1
  if flaw = 6 then h := 2^48 + h
  if flaw = 7 then p := 2^48 + p
  -- The leaves are fillers, but the one at `index` is of c's record.
  let expected := h - p - 1
  let count := min 8100
    (if flaw = 8 then expected + 1 else if flaw = 9 then expected - 1 else expected)
  let place := if p < c then c - p - 1 else 65535
  let index := if flaw = 20 then place + 1 else if flaw = 21 then place - 1 else place
  let leafHeight := if flaw = 22 then c + 1 else c
  let leafEl := if flaw = 23 then current.elHash + 1 else current.elHash
  let leafComet := if flaw = 24 then current.cometHash + 1 else current.cometHash
  let adapters := landRules w.maxBatchBlocks 0
  let leaves := (List.range count).map fun i ↦
    if i = index then adapters.cutLeaf leafHeight leafEl leafComet else 2 * (i + 1)
  let elHash := if late && (← oneIn 8) then 0 else w.nextHash
  let cometHash ← mostly 15 (w.nextHash + 1) (pure 0)
  let stateRoot := if flaw = 10 then 0 else w.nextHash + 2
  -- L1 serves the hash of a past block for 8191 blocks.
  let age ← if flaw = 12 then pick [8192, 8192, 8193, 9000]
    else pick [1, 1, 2, 255, 256, 257, 258, 1000, 8190, 8191]
  let reference ← if flaw = 11 then pick [w.block, w.block + 1, 2^256 - 1] else pure (w.block - age)
  let referenceHash := if flaw = 13 then 0 else w.nextHash + 3
  let blobs ← if flaw = 14 then pure 0 else if flaw = 15 then pick [7, 8] else pick [1, 2, 5, 6]
  let writeOK := flaw != 16
  let env : Land.L1Env := {
    blockNumber := w.block
    blockHash := fun number ↦ if number = reference && number < w.block && w.block - number ≤ 8191
      then referenceHash else 0
    blobs := List.range blobs
    signalServiceWriteOK := writeOK }
  let input : Land.LandInput := ⟨p, h, elHash, cometHash, stateRoot, reference⟩
  -- The proof proves the statement of the call. With a flaw it proves one that differs in the word
  -- `changed` of the preimage, or it has other bytes. A missing record reads as zeros.
  let origin := (inbox.landingAt p).getD ⟨p, 0, 0, 0, 0⟩
  let generation := inbox.generation.getD 0
  let changed ← if 17 ≤ flaw && flaw < 20 then below 16 else pure 16
  let honest := adapters.statementHash
    { Land.statement adapters env generation input origin leaves with referenceHash }
  let rules := landRules w.maxBatchBlocks (if changed < 15 then honest + 1 else honest)
  let proof : List UInt8 := if changed = 15 then [2] else [1]
  return ⟨1, (← below 3) + 1, [p, h, elHash, cometHash, stateRoot, reference, referenceHash, blobs,
      count, index, leafHeight, leafEl, leafComet, generation, origin.elHash, origin.cometHash,
      changed, writeOK.toNat],
    (Land.land rules env inbox input leaves proof).map fun inbox ↦
      { w with inbox, nextHash := w.nextHash + 4 }⟩

/-! ### The owner's calls -/

private def randomCaller : Random Nat := mostly 12 owner ((· + 2) <$> below 2)

private def randomRecover (w : World) (fallback : Bool) : Random Step := do
  let inbox := w.inbox
  let caller ← randomCaller
  let c := inbox.checkpoint
  let nonce := inbox.recoveryNonce
  let next := inbox.schedule.nextRules
  let authorization : RecoveryAuthorization := {
    checkpoint := ← mostly 8 c (pick [c + 1, c - 1, inbox.generationStartHeight.getD 0, 2^48 + c])
    nonce := (← mostly 8 nonce (pick [nonce + 1, nonce - 1, 0, 2^256 - 1])) % 2^256
    validUntil := ← mostly 6 (← pick [w.time, w.time, w.time + 100, 2^256 - 1])
      (pick [w.time - 1, w.time - 1, 0])
    rules := ← mostly 6 (← pick [0, 0, next + 1])
      (pick [next, next + 2, 2^48, 2^48 + next + 1, 2^48 + next + 1]) }
  let call := if fallback then recoverWithFallback else recover
  return ⟨if fallback then 3 else 2, caller, [authorization.checkpoint, authorization.nonce,
      authorization.validUntil, authorization.rules],
    (call inbox caller w.block w.time authorization).map fun inbox ↦ { w with inbox }⟩

private def randomMinTotalStake (w : World) : Random Step := do
  let caller ← randomCaller
  let value ← pick [0, 1, 2^256 - 1, 2^255 + (← below 1000), 10^26 + (← below 1000)]
  return ⟨4, caller, [value], (setMinTotalStake w.inbox.owner caller w.inbox.settings value).map
    fun settings ↦ { w with inbox := { w.inbox with settings } }⟩

/-- Indexes in `keyList`. The first 65 keys have prefix 2, the next 64 prefix 3 and the same X. -/
private def randomKeys : Random (List Nat) := do
  let i ← below 60
  let j := i + 1 + (← below 4)
  let invalid := 129 + (← below 9)
  match ← below 24 with
  | 0 | 1 | 2 | 3 => return [i]
  | 4 | 5 | 6 => return [i, j]
  | 7 => return [i, 65 + i]
  | 8 => return [j, 65 + i]
  | 9 => return List.range 128
  | 10 => return List.range 129
  | 11 => return []
  | 12 => return [i, i]
  | 13 => return [j, i]
  | 14 => return [65 + i, j]
  | 15 => return [0, 138]
  | 16 | 17 | 18 | 19 => return [invalid]
  | 20 | 21 => return [i, invalid]
  | _ => return [i, invalid, 65 + j]

private def randomFallbackKeys (w : World) : Random Step := do
  let caller ← randomCaller
  let indexes ← randomKeys
  let rules : Rules := ⟨decompresses, keysId⟩
  return ⟨5, caller, indexes.length :: indexes,
    (setFallbackKeys rules w.inbox.owner caller w.inbox.settings (keysOf indexes)).map
      fun settings ↦ { w with inbox := { w.inbox with settings } }⟩

private def randomInvalidate (w : World) : Random Step := do
  let caller ← randomCaller
  let nonce := w.inbox.recoveryNonce
  let expected := (← mostly 3 nonce (pick [nonce + 1, nonce - 1, 0, 2^256 - 1])) % 2^256
  return ⟨6, caller, [expected], (invalidateRecoveryNonce w.inbox caller expected).map
    fun inbox ↦ { w with inbox }⟩

private def randomGeneration (w : World) : Random Nat := do
  let generation := w.inbox.generation.getD 0
  mostly 10 generation (pick [generation + 1, generation - 1, 2^48 + generation])

private def randomTime (earliest : Nat) (also : List Nat) : Random Nat := do
  mostly 4 (← pick ([earliest, earliest + 1, earliest + 500, earliest + 3000, 2^48 - 1] ++ also))
    (pick [earliest - 1, earliest - 1, 1, 2^48, 2^48 + earliest])

private def randomScheduleRules (w : World) : Random Step := do
  let caller ← randomCaller
  let expected ← randomGeneration w
  let next := w.inbox.schedule.nextRules
  let rules ← mostly 5 (← pick [next, next + 1, next + 1])
    (pick [next + 2, next - 1, 2^48 + next, 2^48 + next + 1, 2^48 - 1])
  let time ← randomTime (w.time + w.inbox.scheduleMaxAnchorAge.getD 0) []
  return ⟨7, caller, [expected, rules, time],
    (scheduleRules w.inbox caller expected rules time w.time).map
      fun schedule ↦ { w with inbox := { w.inbox with schedule } }⟩

private def randomScheduleStop (w : World) : Random Step := do
  let caller ← randomCaller
  let expected ← randomGeneration w
  let time ← randomTime (w.time + w.inbox.scheduleMaxAnchorAge.getD 0) [0]
  return ⟨8, caller, [expected, time], (scheduleStop w.inbox caller expected time w.time).map
    fun schedule ↦ { w with inbox := { w.inbox with schedule } }⟩

/-! ### The start, and what is not a modeled call -/

/-- `activate` on a new network, `setEtnaGenesis` on a switching one. -/
private def startCall (w : World) (height elHash : Nat) : Step :=
  let stateRoot := w.nextHash + 1
  ⟨0, owner, [height, elHash, stateRoot],
    (L2StakingProtocol.start w.inbox height w.block w.time elHash).map fun inbox ↦ { w with
      inbox, nextHash := w.nextHash + 2
      atStart := if w.switching then w.atStart else [⟨0, stateRoot⟩] }⟩

/-- The run's start. On a switching network it is one that the Inbox refuses, unless `valid`. -/
private def randomStart (w : World) (valid : Bool) : Random Step := do
  if valid || !w.switching then return startCall w w.startHeight w.nextHash
  if ← oneIn 2 then return startCall w w.startHeight 0
  return startCall w (2^48 + w.startHeight) w.nextHash

/-- An Inbox upgrade that changes `maxAnchorAge` alone. No modeled call does this. -/
private def upgrade (w : World) : Random Step := do
  let age ← pick [1152, 1153, 1500, 2400, 7200]
  return ⟨9, owner, [age], some { w with inbox := { w.inbox with timing := ⟨age⟩ } }⟩

/-- `saveCheckpoint` by the Unzen Inbox (START-10-5), accepted at any height before the start. The
model has it only as `checkpointStore`'s `atStart`. -/
private def forward (w : World) (height root : Nat) : Step :=
  ⟨10, owner, [height, root],
    if w.switching && w.inbox.generation.isNone && root ≠ 0 && height < limit48 then
      some { w with atStart := ⟨height, root⟩ :: w.atStart, nextHash := w.nextHash + 1 }
    else none⟩

private def randomForward (w : World) : Random Step := do
  return forward w (w.startHeight + (← below 12)) (← mostly 3 w.nextHash (pure 0))

/-- Puts the Inbox near the limits of its counters, which no practical number of calls reaches. In
half the cases the recovery nonce stays, because its limit can hide that of the generation. -/
private def plant (w : World) : Random Step := do
  let generation := 2^48 - 2 - (← below 3)
  let nonce ← mostly 2 w.inbox.recoveryNonce ((2^256 - 2 - ·) <$> below 5)
  let rules := 2^48 - 2 - (← below 3)
  let origin := (w.inbox.originAt 0).getD ⟨0, 0, 0, 0, w.inbox.timing⟩
  return ⟨11, owner, [generation, nonce, rules], some { w with inbox := { w.inbox with
    generation := some generation, recoveryNonce := nonce
    origins := (generation, origin) :: w.inbox.origins
    schedule := { w.inbox.schedule with activeRules := rules, nextRules := rules } } }⟩

/-! ### Runs -/

/-- The last times before a pending rules change or stop at `time` locks or takes effect. -/
private def edges (w : World) (time : Nat) : List Nat :=
  let age := w.inbox.scheduleMaxAnchorAge.getD 0
  if time = 0 || time = 2^48 - 1 then [] else [time - age - 1, time - age, time - 1, time]

private def advance (w : World) : Random World := do
  let schedule := w.inbox.schedule
  let ahead := (edges w schedule.rulesTime ++ edges w schedule.stopTime).filter (w.time < ·)
  let time ← if !ahead.isEmpty && (← oneIn 5) then pick ahead
    else (w.time + ·) <$> pick [0, 0, 1, 12, 12, 24, 200]
  return { w with time, block := w.block + (← pick [0, 1, 1, 1, 2, 17, 300]) }

private def randomCall (w : World) (late : Bool) : Random Step := do
  if (edges w w.inbox.schedule.rulesTime).contains w.time && (← oneIn 2) then
    return ← randomScheduleRules w
  if (edges w w.inbox.schedule.stopTime).contains w.time && (← oneIn 2) then
    return ← randomScheduleStop w
  match ← below 40 with
  | 0 | 1 | 2 | 3 => randomRecover w false
  | 4 | 5 => randomRecover w true
  | 6 => randomMinTotalStake w
  | 7 | 8 | 9 => randomFallbackKeys w
  | 10 | 11 => randomInvalidate w
  | 12 | 13 | 14 | 15 | 16 | 17 => randomScheduleRules w
  | 18 | 19 | 20 | 21 | 22 => randomScheduleStop w
  | 23 => upgrade w
  | 24 => randomForward w
  | 25 => randomStart w (← oneIn 2)
  | _ => randomLand w late

/-- The numbers that the contract stores for the state (appendix B), and for an accepted landing the
checkpoint that it saved. -/
private def digests (w : World) (operation : Nat) : List Nat :=
  let inbox := w.inbox
  let s := inbox.schedule
  let store := Funds.checkpointStore w.atStart inbox
  [ [inbox.generation.getD 0, inbox.checkpoint, inbox.checkpointHash, inbox.recoveryNonce,
      s.activeRules + 2^48 * s.nextRules + 2^96 * s.rulesTime + 2^144 * s.stopTime],
    inbox.settings.keysHash :: inbox.settings.minTotalStake :: keyWords inbox.settings.keys,
    inbox.landings.flatMap fun r ↦ [r.parent + 2^48 * r.generation, r.elHash, r.cometHash],
    inbox.origins.flatMap fun (_, r) ↦
      [r.height, r.l1Block, r.timestamp, r.fallbackKeysHash, r.timing.maxAnchorAge],
    store.map (fun saved ↦ (SignalService.checkpointStateRoot store saved.blockId).getD 0) ++
      if operation = 1 then (inbox.signals.take 1).flatMap fun s ↦ [s.height, s.hash, s.stateRoot]
      else []
  ].map digest

/-- A number as its length in bytes, then its bytes. -/
private def wide (n : Nat) : List UInt8 :=
  let size := if n = 0 then 0 else n.log2 / 8 + 1
  bytesBE 1 size ++ bytesBE size n

/-- A run as JSON, with the operations that it made and whether each was accepted. -/
private def run (name : Nat) : Random (JVal × List (Nat × Bool)) := do
  let switching := name % 2 == 1
  let startHeight ← if !switching then pure 0
    else if name % 8 = 5 then pick [2^48 - 2, 2^48 - 9, 2^48 - 40, 2^48 - 1]
    else pick [1, 1000, 123456]
  let keys := List.range (1 + (← below 3))
  let minTotalStake ← pick [0, 10^26, 2^256 - 1]
  let age ← pick [1152, 1200, 7200]
  let maxBatchBlocks ← pick [1, 2, 4, 6, 10, 16, 40, 200, 8044]
  let time ← if name % 16 = 7 then pure (2^48 - 9000) else (1700000000 + ·) <$> below 1000
  let mut w : World := {
    inbox := {
      owner, timing := ⟨age⟩, settings := ⟨keysOf keys, keysId (keysOf keys), minTotalStake⟩ }
    switching, startHeight, maxBatchBlocks, time, block := 20000 + (← below 1000) }
  let mut numbers := [switching.toNat, maxBatchBlocks, age, minTotalStake, keys.length] ++ keys
  let mut bytes := [numbers.flatMap wide]
  let mut outcomes : List (Nat × Bool) := []
  let unstarted ← below 24
  for i in List.range steps do
    if i ≠ 0 then w ← advance w
    let step ← if i = 0 then
        if switching then pure (forward w startHeight w.nextHash) else randomStart w true
      else if switching && i = unstarted + 1 then randomStart w true
      else if switching && i ≤ unstarted then
        match ← below 4 with
        | 0 => randomForward w
        | 1 => randomStart w false
        | _ => randomCall w false
      else if name % 5 = 4 && i = unstarted + 2 then plant w
      else randomCall w (steps - 12 ≤ i)
    numbers := [w.block, w.time, step.operation, step.caller] ++ step.arguments ++
      [step.next.isSome.toNat]
    if let some next := step.next then
      w := next
      numbers := numbers ++ digests w step.operation
    bytes := numbers.flatMap wide :: bytes
    outcomes := (step.operation, step.next.isSome) :: outcomes
  return (jObj [("id", jStr s!"run-{name}"), ("calls", jHex bytes.reverse.flatten)], outcomes)

def file : Except String String :=
  Traces.file "inbox-traces" (List.range 9) ((List.range runs).map fun name ↦
    ((run name).run (UInt64.ofNat (104729 * name + 4242))).1)
    [("keys", jHex (keyList.flatMap fun key ↦ encode [(2, key / limit256), (32, key % limit256)]))]

end Etna.Vectors.InboxTraces
