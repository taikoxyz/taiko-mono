import EtnaProofs.Handover

namespace Etna.HandoverRegression
open Design Design.Handover Design.PerBlockCommittee

private def rules : Rules := ⟨fun _ ↦ true, fun _ ↦ 0⟩

private def unit : Nat := 10^23
private def config : L2Staking.Config := ⟨6, 10 * unit, unit, 1, 1, 100, 302529, 100, 21, 20, 1000⟩
private def adapters : L2Staking.Adapters :=
  ⟨fun _ _ _ ↦ true, fun _ _ ↦ none, fun _ ↦ true⟩

private def initialStore (cfg : L2Staking.Config) (stakes : List Nat) : L2Staking.State :=
  let regs := stakes.zipIdx.map fun (stake, i) ↦
    (127, L2Staking.Call.transaction 227 (i+1) (.register ⟨i+1, 2, i+1⟩ (stake * unit) 0))
  L2Staking.runCalls adapters (L2Staking.State.empty cfg)
    (regs ++ [(128, .blockStart 0 0 true)])

private def observed (powers : List Nat) (store : Nat := 256) : Observation where
  state := L2Staking.onBlockStart
    (initialStore { config with minStake := unit, nMax := powers.length } powers)
    store L2Staking.systemCaller 0 0 true
  ready := fun _ ↦ true
  controller := id
  authorizations := [⟨[.forfeit 3], [.landed 255 false], true⟩]

private def six := observed [1, 1, 1, 1, 1, 1]
private def offlineFirstTwo (key : Hash) : Bool := decide (2 < key % limit256)

-- RECOV-8-21.j to 21.l. A transaction in the store block is too late for that store.
-- Two of eight keys can carry exactly one third of the recorded power.
private def changed : Observation :=
  { observed [2, 2, 1, 1, 1, 1, 2, 2] 384 with ready := offlineFirstTwo }

private def pendingUpdate : Authorization := ⟨[.setMinStake (25 * unit)], [.outstanding], true⟩
private def pendingForfeit : Authorization := ⟨[.forfeit 3], [.outstanding], true⟩
private def stale : Observation :=
  { six with authorizations := [⟨[.forfeit 3], [.landed 256 false], true⟩] }
private def fresh : Observation := { observed [1, 1, 1, 1, 1, 1] 384 with authorizations := stale.authorizations }

example : check rules 128 (some stale) = false ∧
    check rules 128 (some { six with authorizations := [pendingUpdate] }) = false ∧
    check rules 128 (some six) = true ∧ check rules 128 (some changed) = false ∧
    check rules 128 (some { six with controller := fun k ↦ (k % limit256) / 2 }) = false := by
  decide +kernel

example : mayLowerThreshold rules 128 (some six) (some changed) = false ∧
    mayLowerThreshold rules 128 (some six) none = false ∧
    mayLowerThreshold rules 128 none (some six) = false ∧
    mayLowerThreshold rules 128 (some stale) (some six) = false ∧
    mayLowerThreshold rules 128 (some fresh)
      (some { fresh with authorizations := pendingForfeit :: fresh.authorizations }) = false ∧
    mayLowerThreshold rules 128 (some fresh) (some fresh) = true ∧
    mayLowerThreshold rules 128 (some six)
      (some { six with authorizations := [⟨[.forfeit 3], [.landed 257 false], true⟩] }) = false ∧
    mayLowerThreshold rules 128 (some six) (some { six with ready := fun k ↦ k != compressedKey 2 1 })
      = true := by decide +kernel

-- RECOV-8-21.p and 21.q. Without a forfeiture, the generation boundary still applies.
private def noForfeit : Observation := { six with authorizations := [] }

example : check rules 256 (some noForfeit) = false ∧
    mayLowerThreshold rules 255 (some noForfeit) (some noForfeit) = true ∧
    check rules 128 (some (observed [1, 1, 1])) = false ∧
    check rules 128 (some (observed [1, 1, 1, 1])) = true := by decide +kernel

-- RECOV-8-20.f and 20.l. The margin at the previous full store excludes later top-ups.
private def afterRelease (topUp : Nat) : Nat × Nat × Option (List Nat) :=
  let old := initialStore config (List.replicate 6 10)
  let changes := if topUp = 0 then []
    else [(200, L2Staking.Call.transaction 300 2 (.topUp 1 topUp))]
  let next := L2Staking.runCalls adapters old (changes ++ [(256, .blockStart 0 1 true)])
  let target := decision rules 256 (L2StakingProtocol.snapshotWords next.snapshot)
    ⟨55 * unit, 0⟩ [compressedKey 2 7]
  (old.snapshot.totalStake, next.snapshot.totalStake, target.map (fun ms ↦ ms.map Member.power))

example : afterRelease 0 = (60 * unit, 50 * unit, some [1]) ∧
    afterRelease (5 * unit) = (60 * unit, 55 * unit, some [15, 10, 10, 10, 10]) ∧
    afterRelease (6 * unit) = (60 * unit, 56 * unit, some [16, 10, 10, 10, 10]) := by
  decide +kernel

-- LIMIT-12-26. Two seats on one host miss together with 21 of 71 units, above the
-- 16-unit margin. Only the first falls below minStake after the 1% penalty.
private def sharedHost := initialStore { config with nMax := 7, missReleaseLimit := 2 }
  [10, 11, 10, 10, 10, 10, 10]

example :
    let next := L2Staking.onBlockStart sharedHost 256 L2Staking.systemCaller 0 3 true
    sharedHost.snapshot.totalStake = 71 * unit ∧
    L2Staking.bondInSeat next 0 = none ∧ L2Staking.bondInSeat next 1 = some 1 ∧
    next.snapshot.totalStake = 6089 * unit / 100 ∧
    (decision rules 256 (L2StakingProtocol.snapshotWords next.snapshot)
      ⟨55 * unit, 0⟩ [compressedKey 2 8]).map List.length = some 6 := by decide +kernel

-- LIMIT-12-26. The first seat already has one miss when both keys stop signing.
-- Their releases straddle the full store at 256 even though both stay above minStake.
private def unequalCounts := initialStore
  { config with nMax := 7, missLimit := 3, missReleaseLimit := 3 } (List.replicate 7 12)

example :
    let first := L2Staking.runCalls adapters unequalCounts
      [(254, .blockStart 0 1 true), (255, .blockStart 0 3 true), (256, .blockStart 0 3 true)]
    let second := L2Staking.onBlockStart first 257 L2Staking.systemCaller 0 2 true
    let next := L2Staking.onBlockStart second 384 L2Staking.systemCaller 0 0 true
    L2Staking.bondInSeat first 0 = none ∧
    (L2Staking.liveSeat first 1).map (·.misses) = some 2 ∧
    L2Staking.bondInSeat second 1 = none ∧
    (L2Staking.bondAt second 0).map (·.effStake) = some (1188 * unit / 100) ∧
    (L2Staking.bondAt second 1).map (·.effStake) = some (1188 * unit / 100) ∧
    second.snapshot.totalStake = 72 * unit ∧ next.snapshot.totalStake = 60 * unit := by
  decide +kernel

-- Both seats are released at 255. A top-up in the same block puts only the first
-- bond back into the full store at 256.
example :
    let old := initialStore { config with nMax := 7 } [11, 11, 10, 10, 10, 10, 10]
    let released := L2Staking.onBlockStart old 255 L2Staking.systemCaller 0 3 true
    let next := L2Staking.runCalls adapters released
      [(255, .transaction 355 1 (.topUp 0 (11 * unit / 100))), (256, .blockStart 0 0 true)]
    L2Staking.bondInSeat released 0 = none ∧ L2Staking.bondInSeat released 1 = none ∧
    L2Staking.bondInSeat next 0 = some 0 ∧ L2Staking.bondInSeat next 1 = none ∧
    next.snapshot.totalStake = 61 * unit := by decide +kernel

-- A top-up can restore the seat without restoring the stake lost to the penalty.
private def retake (amount : Nat) : Option (Nat × List Nat) := do
  let old := initialStore config [11, 10, 10, 10, 10, 10]
  let released := L2Staking.onBlockStart old 256 L2Staking.systemCaller 0 1 true
  let result ← L2Staking.execute released adapters ⟨256, 356, 1, false⟩ (.topUp 0 amount)
  guard (L2Staking.bondInSeat released 0 == none && L2Staking.bondInSeat result.state 0 == some 0)
  let next := L2Staking.onBlockStart result.state 384 L2Staking.systemCaller 0 0 true
  let sizes ← [old, released, next].mapM fun s ↦ do
    let target ← decision rules s.snapshot.height (L2StakingProtocol.snapshotWords s.snapshot)
      ⟨61 * unit, 0⟩ [compressedKey 2 7]
    return target.length
  return (next.snapshot.totalStake, sizes)

example : retake (unit / 100) = some (609 * unit / 10, [6, 1, 1]) ∧
    retake (11 * unit / 100) = some (61 * unit, [6, 1, 6]) := by decide +kernel

-- RECOV-8-20a.k to 20a.m and the release limit. Each case starts one miss before
-- a penalty with the specified remaining balance.
private def nextMiss (taiko misses : Nat) : Option (Nat × Option Nat) := do
  let cfg := { config with missLimit := 21600, missReleaseLimit := 64800 }
  let result ← L2Staking.execute (L2Staking.State.empty cfg) adapters ⟨1, 1, 1, false⟩
    (.register ⟨1, 2, 1⟩ (taiko * 10^18) 0)
  let prior := L2Staking.writeSeat result.state 0 (some ⟨0, misses⟩)
  let after := L2Staking.onBlockStart prior (misses + 2) L2Staking.systemCaller 0 1 true
  let bond ← L2Staking.bondAt after 0
  return (bond.effStake, bond.seat)

example : nextMiss 1000000 21599 = some (990000 * 10^18, none) ∧
    nextMiss 1020000 21599 = some (1009800 * 10^18, some 0) ∧
    nextMiss 1009800 43199 = some (999702 * 10^18, none) ∧
    nextMiss 2000000 64799 = some (1980000 * 10^18, none) := by decide +kernel

-- RECOV-8-21.s,t. A store at 128 precedes the transaction at 128, even after the
-- snapshot stamp advances. Raising to exactly 20 is the control with no release.
private def readiness (state : L2Staking.State) (history : List Authorization) : Observation where
  state := state
  authorizations := history
  ready := fun key ↦ key != compressedKey 2 1
  controller := id

private def candidateCommit (stored : L2Staking.State)
    (ready : Hash → Bool := (readiness stored []).ready) : Option (Nat × Nat × Bool) := do
  let height := stored.snapshot.height
  let target ← decision rules height (L2StakingProtocol.snapshotWords stored.snapshot)
    ⟨90 * unit, 0⟩ [compressedKey 2 6]
  let voters := target.filter fun m ↦ ready m.key
  let blockId : PerBlockGuest.BlockId := ⟨7, 1, 8⟩
  let votes := voters.map fun m ↦ ⟨m.key, 2, height + 2, 0, some blockId, 0, []⟩
  let commit := PerBlockGuest.validCommit rules (fun _ _ ↦ true) "chain" (height + 2) 7 target
    ⟨height + 2, 0, blockId, votes⟩
  return (PerBlockGuest.votingPower voters, PerBlockGuest.votingPower target, commit)

private def handoverAfterRaise (minimum : Nat) :
    Option (List Bool × Bool × Nat × Nat × Bool) := do
  let prior := initialStore config [30, 30, 30, 20]
  let raised ← L2Staking.execute prior adapters ⟨128, 228, config.dao, false⟩
    (.setMinStake (minimum * unit))
  let released := raised.minStakeEvents.any fun
    | .seatReleased _ _ => true
    | _ => false
  let history : List Authorization := [⟨[.setMinStake (minimum * unit)], [.landed 128 released], true⟩]
  let before := L2Staking.onBlockStart raised.state 129 L2Staking.systemCaller 0 0 true
  guard (before.snapshot.height == 129 && before.snapshot.lastFullStoreHeight == 128)
  let permit := mayLowerThreshold rules 0 (some (readiness prior []))
  let pending := some (readiness prior [pendingUpdate])
  let missing := some (readiness before [])
  let reported := some (readiness before history)
  let stored := L2Staking.onBlockStart before 256 L2Staking.systemCaller 0 0 true
  let later := readiness stored history
  let permits := [some (readiness prior []), pending, missing, reported].map permit
  guard (check rules 0 (some (readiness raised.state history)) == !released)
  return (permits, check rules 0 (some later), ← candidateCommit stored)

-- Even if the release event is omitted, the live seats expose the loss of power.
example : handoverAfterRaise 30 = some ([true, false, false, false], false, 60, 90, false) ∧
    handoverAfterRaise 20 = some ([true, false, true, true], true, 80, 110, true) := by decide +kernel

private def afterRemoval (action : L2Staking.Action) (remaining : Nat) :
    Option (Bool × Bool × Nat × Nat × Bool) := do
  let prior := initialStore config [30, 30, 30, 20]
  let auth := { adapters with recoverVote := fun _ sig ↦ if sig = 41 ∨ sig = 42 then some 4 else none }
  let removed ← L2Staking.execute prior auth ⟨128, 228, 4, false⟩ action
  let bond ← L2Staking.bondAt removed.state 3
  guard (bond.exitHeight == 128 && bond.effStake == remaining && bond.seat.isNone)
  let a := L2Staking.onBlockStart removed.state 129 L2Staking.systemCaller 0 0 true
  let b := L2Staking.onBlockStart a 130 L2Staking.systemCaller 0 0 true
  guard ((← candidateCommit b) == (80, 110, true))
  let later := L2Staking.onBlockStart b 256 L2Staking.systemCaller 0 0 true
  return (check rules 0 (some (readiness a [])), check rules 0 (some (readiness b [])),
    ← candidateCommit later)

example :
    let a : L2Staking.Vote := ⟨2, 127, 0, ⟨some 11, 1, some 12⟩, 227, 0, 0⟩
    let b := { a with blockId := ⟨some 21, 1, some 22⟩ }
    afterRemoval (.requestExit 3) (20 * unit) = some (false, false, 60, 90, false) ∧
    afterRemoval (.slashDoubleSign 3 a b 41 42) 0 = some (false, false, 60, 90, false) := by
  decide +kernel

-- Replacing an exiting key with the same stake leaves totals unchanged. The DAO
-- still needs readiness and common-control information for the new key.
private def replacedSeat : Option (Bool × Bool × Bool) := do
  let prior := initialStore config [30, 30, 30, 20]
  let left ← L2Staking.execute prior adapters ⟨128, 228, 4, false⟩ (.requestExit 3)
  let joined ← L2Staking.execute left.state adapters ⟨128, 228, 5, false⟩
    (.register ⟨5, 2, 5⟩ (20 * unit) 0)
  let live := readiness joined.state []
  let permit := mayLowerThreshold rules 0 (some (readiness prior []))
  let key := compressedKey 2 5
  return (permit (some live), permit (some { live with ready := fun k ↦ live.ready k && k != key }),
    permit (some { live with controller := fun k ↦ if k == key then compressedKey 2 2 else k }))

example : replacedSeat = some (true, false, false) := by decide +kernel

-- A top-up needs no DAO authorization. It has already executed by the second check,
-- but it cannot change the recorded voting power until the next full store.
private def handoverAfterTopUp (amount : Nat) (bond : Nat := 0) :
    Option (Bool × Bool × Nat × Nat × Bool) := do
  let first := initialStore config [30, 30, 30, 20]
  let prior := L2Staking.onBlockStart first 256 L2Staking.systemCaller 0 0 true
  let paid ← L2Staking.execute prior adapters ⟨256, 356, bond + 1, false⟩
    (.topUp bond (amount * unit))
  let finalCheck := L2Staking.onBlockStart paid.state 257 L2Staking.systemCaller 0 0 true
  let allowed := mayLowerThreshold rules 0 (some (readiness first []))
    (some (readiness finalCheck []))
  let stored := L2Staking.onBlockStart finalCheck 384 L2Staking.systemCaller 0 0 true
  return (allowed, check rules 0 (some (readiness stored [])), ← candidateCommit stored)

-- Topping up a ready member instead leaves quorum but gives that member one third.
example : handoverAfterTopUp 9 = some (true, true, 80, 119, true) ∧
    handoverAfterTopUp 10 = some (false, false, 80, 120, false) := by decide +kernel

example : handoverAfterTopUp 10 1 = some (false, false, 90, 120, true) := by decide +kernel

-- Two offline parties each stay below one third. Only their combined power blocks
-- the first handover. A later top-up restores live quorum before the store catches up.
private def quorumOnly : Option (Bool × Bool × Bool × Bool) := do
  let start := initialStore config [20, 10, 20, 20, 20, 20]
  let paid ← L2Staking.execute start adapters ⟨129, 229, 2, false⟩ (.topUp 1 (10 * unit))
  let stored := L2Staking.onBlockStart paid.state 256 L2Staking.systemCaller 0 0 true
  let restored ← L2Staking.execute stored adapters ⟨256, 356, 3, false⟩ (.topUp 2 unit)
  let freshStore := L2Staking.onBlockStart restored.state 384 L2Staking.systemCaller 0 0 true
  let observe := fun state ↦ some { readiness state [] with
    ready := fun k ↦ k != compressedKey 2 1 && k != compressedKey 2 2 }
  let permit := mayLowerThreshold rules 0
  return (permit (observe paid.state) (observe freshStore), permit (observe start) (observe paid.state),
    permit (observe start) (observe restored.state), permit (observe start) (observe freshStore))

example : quorumOnly = some (false, false, false, true) := by decide +kernel

-- Two half-units on different bonds cannot be pooled into a voting unit (STAKE-4.1-14e).
private def fractionalPower : Option (Bool × Bool) := do
  let prior := initialStore config [30, 30, 30, 20]
  let paid ← L2Staking.execute prior adapters ⟨128, 228, 1, false⟩ (.topUp 0 (10 * unit))
  let first ← L2Staking.execute paid.state adapters ⟨128, 228, 2, false⟩ (.topUp 1 (unit / 2))
  let split ← L2Staking.execute first.state adapters ⟨128, 228, 3, false⟩ (.topUp 2 (unit / 2))
  let whole ← L2Staking.execute first.state adapters ⟨128, 228, 2, false⟩ (.topUp 1 (unit / 2))
  return (check rules 0 (some (readiness split.state [])),
    check rules 0 (some (readiness whole.state [])))

example : fractionalPower = some (false, true) := by decide +kernel

private def settled : List Authorization :=
  [⟨[.forfeit 3], [.landed 255 false], true⟩, ⟨[.setMinStake (25 * unit)], [.landed 254 true], true⟩,
   ⟨[.setMinStake (25 * unit)], [.impossible], true⟩, ⟨[.setMinStake (25 * unit)], [.landed 256 false], true⟩]
private def current := some { six with authorizations := settled }
private def step := advance rules 128

private def issue (o : Observation) (calls : List Change) : Action :=
  .issue ⟨calls, o, false, false⟩

private def update (earlier : List Authorization) : Action :=
  issue { six with authorizations := earlier } [.setMinStake unit]

-- A pending forfeiture alone does not serialize updates (STAKE-4.1-40a.y-aa).
example : step .idle (update (pendingUpdate :: settled)) = none ∧
    step .idle (update (settled ++ [pendingUpdate])) = none ∧
    step .idle (update (pendingForfeit :: settled)) = some .idle ∧
    step .idle (update settled) = some .idle := by decide +kernel

-- STAKE-4.1-40a.ae-ah. The DAO is idle after handover. The stored candidate
-- still has 80/110 ready, but only 60/90 would remain after raising to 30.
private def beforeRaise := readiness (initialStore config [30, 30, 30, 20]) []

example : step .idle (issue beforeRaise [.setMinStake (20 * unit)]) = some .idle ∧
    step .idle (issue beforeRaise [.setMinStake (30 * unit)]) = none ∧
    step .idle (issue { beforeRaise with ready := fun _ ↦ true }
      [.setMinStake (30 * unit)]) = none := by decide +kernel

private def forced (o : Observation) (maximum fallback : Bool) : Action :=
  .issue ⟨[.setMinStake (30 * unit)], o, maximum, fallback⟩

example : step .idle (forced beforeRaise true false) = none ∧
    step .idle (forced beforeRaise false true) = none ∧
    step .idle (forced beforeRaise true true) = some .idle ∧
    step .idle (forced { beforeRaise with authorizations := [pendingUpdate] } true true) = none ∧
    step .idle (forced { beforeRaise with authorizations :=
      [⟨[.setMinStake (25 * unit)], [], false⟩] } true true) = none ∧
    step .scheduled (forced beforeRaise true true) = none := by decide +kernel

-- STAKE-4.1-40a.ai. The same raise fails on retry when a second signer goes offline.
example :
    let o := readiness (initialStore config (List.replicate 6 20)) []
    let retry := { o with ready := fun k ↦ o.ready k && k != compressedKey 2 2 }
    step .idle (issue o [.setMinStake (20 * unit)]) = some .idle ∧
    step .idle (issue retry [.setMinStake (20 * unit)]) = none ∧
    step .idle (issue retry [.setMinStake (9 * unit)]) = some .idle := by decide +kernel

-- STAKE-4.1-40a.aj to 40a.al and FORF-4.4-20.f. Force the rejected batch through the
-- ledger to check what a full store would select.
private def combinedRelease : Option ((Nat × Nat) × (Nat × Nat) × Nat × Nat × Bool) := do
  let s := initialStore config [30, 30, 30, 25, 20]
  let o := readiness s []
  let power := fun (ms : List Member) ↦
    (PerBlockGuest.votingPower (ms.filter fun m ↦ o.ready m.key), PerBlockGuest.votingPower ms)
  let raise := Change.setMinStake (25 * unit)
  let take := Change.forfeit 3
  let permit := fun obs calls ↦ (step .idle (issue obs calls)).isSome
  guard (permit o [raise] && permit o [take])
  guard (!permit o [raise, take] && !permit o [take, raise])
  guard (!permit (readiness s [pendingForfeit]) [raise])
  guard (!permit (readiness s [pendingUpdate]) [take])
  guard (permit (readiness s [⟨[take], [.impossible], true⟩]) [raise])
  guard ((step .idle (.issue ⟨[take, raise], o, true, true⟩)).isSome)
  let projected := L2Staking.buildSnapshot (project s raise) 129
  let raiseOnly ← candidateMembers rules (L2StakingProtocol.snapshotWords projected).seats
  let ctx : L2Staking.Context := ⟨129, 229, config.dao, false⟩
  let forfeited ← L2Staking.execute s adapters ctx (.forfeit 3 777 300)
  let live := L2Staking.buildSnapshot forfeited.state 129
  let remaining ← candidateMembers rules (L2StakingProtocol.snapshotWords live).seats
  guard (powerChecks remaining o.ready o.controller && !permit (readiness forfeited.state []) [raise])
  let raised ← L2Staking.execute forfeited.state adapters ctx (.setMinStake (25 * unit))
  let next := L2Staking.onBlockStart raised.state 256 L2Staking.systemCaller 0 0 true
  return (power raiseOnly, power remaining, ← candidateCommit next)

example : combinedRelease = some ((85, 115), (80, 110), 60, 90, false) := by decide +kernel

-- FORF-4.4-20.g,h. A store between messages can see 90/140 ready. The atomic
-- batch leaves 90/120 ready and never exposes the intermediate state.
example :
    let initial := initialStore config [30, 30, 30, 30, 20, 20]
    let o := { readiness initial [] with
      ready := fun k ↦ k != compressedKey 2 1 && k != compressedKey 2 6 }
    let pending := { o with authorizations := [⟨[.forfeit 4], [.outstanding], true⟩] }
    let compatible := { o with authorizations := [⟨[.forfeit 5], [.outstanding], true⟩] }
    step .idle (issue compatible [.setMinStake (20 * unit)]) = some .idle ∧
    step .idle (issue o [.forfeit 4, .forfeit 5]) = some .idle ∧
    step .idle (issue o [.forfeit 5]) = some .idle ∧
    step .idle (issue pending [.forfeit 5]) = none ∧
    step .idle (issue o [.forfeit 4]) = none := by decide +kernel

-- ACCEPTANCE, STAKE-4.1-40a. A second delivery in block 256 misses that
-- block's store. The set selected at 256 can commit at 258, but the set
-- selected at 384 lacks quorum at 386.
private def delayedRelease (first second : L2Staking.Action) :
    Option ((Nat × Nat × Bool) × Nat × Nat × Bool) := do
  let s := initialStore config [30, 30, 30, 25, 20]
  let a ← L2Staking.execute s adapters ⟨255, 355, config.dao, false⟩ first
  let between := L2Staking.onBlockStart a.state 256 L2Staking.systemCaller 0 0 true
  let b ← L2Staking.execute between adapters ⟨256, 356, config.dao, false⟩ second
  let next := L2Staking.onBlockStart b.state 384 L2Staking.systemCaller 0 0 true
  guard (b.state.snapshot.lastFullStoreHeight == 256 && next.snapshot.lastFullStoreHeight == 384)
  return (← candidateCommit b.state, ← candidateCommit next)

example :
    let raise := L2Staking.Action.setMinStake (25 * unit)
    let take := L2Staking.Action.forfeit 3 777 400
    delayedRelease raise take = some ((85, 115, true), 60, 90, false) ∧
    delayedRelease take raise = some ((80, 110, true), 60, 90, false) := by decide +kernel

-- FORF-4.4-20.g,h with three messages. Every single delivery passes, as does
-- the final state. Removing both ready twenties first exposes the only bad pair.
private def middleDelivery : Option ((Nat × Nat × Bool) × Nat × Nat × Bool) := do
  let initial := initialStore { config with nMax := 7 } [30, 30, 30, 30, 20, 20, 20]
  let paid ← L2Staking.execute initial adapters ⟨129, 229, 2, false⟩ (.topUp 1 1)
  let s := paid.state
  let o := { readiness s [] with ready := fun k ↦ k != compressedKey 2 1 && k != compressedKey 2 7 }
  let pending := fun id ↦ (⟨[.forfeit id], [.outstanding], true⟩ : Authorization)
  let permit := fun earlier calls ↦
    (step .idle (issue { o with authorizations := earlier } calls)).isSome
  guard ([4, 5, 6].all fun id ↦ permit [] [.forfeit id])
  guard (permit [pending 6] [.forfeit 5] && permit [] [.forfeit 4, .forfeit 5, .forfeit 6])
  let request : Request := ⟨[.forfeit 4], { o with authorizations := [pending 6, pending 5] },
    false, false⟩
  guard ((step .idle (.issue request)).isNone)
  let totals := request.projectedStores.map (·.totalStake)
  guard (totals.contains (140 * unit + 1) && totals.contains (120 * unit + 1))
  let ctx : L2Staking.Context := ⟨255, 355, config.dao, false⟩
  let a ← L2Staking.execute s adapters ctx (.forfeit 4 777 400)
  let b ← L2Staking.execute a.state adapters ctx (.forfeit 5 777 400)
  let c ← L2Staking.execute b.state adapters ctx (.forfeit 6 777 400)
  let commit := fun state ↦ candidateCommit
    (L2Staking.onBlockStart state 256 L2Staking.systemCaller 0 0 true) o.ready
  return (← commit b.state, ← commit c.state)

example : middleDelivery = some ((90, 140, false), 90, 120, true) := by decide +kernel

-- RECOV-8-21.u,v. Both checks require resolution of every authorization of either kind.
example : [pendingUpdate, pendingForfeit].all (fun pending ↦
    let unresolved := some { six with authorizations := pending :: settled }
    !mayLowerThreshold rules 128 unresolved current &&
    !mayLowerThreshold rules 128 current unresolved) = true ∧
    mayLowerThreshold rules 128 current current = true ∧
    check rules 128 (some { six with authorizations :=
      ⟨[.setMinStake (25 * unit)], [.landed 257 true], true⟩ :: settled }) = false := by decide +kernel

-- STAKE-4.1-40a.ab–ad and RECOV-8-21.ac. The switch was deferred at S = 128.
-- A successful retry can clear issuance while handover still needs a newer store.
private def routeChecks (routes : List Status) (closed : Bool) : Bool × Bool × Bool :=
  let history : List Authorization := [⟨[.setMinStake (25 * unit)], routes, closed⟩]
  let snapshot := some { six with authorizations := history }
  let issue := (step .idle (update history)).isSome
  (issue, mayLowerThreshold rules 128 snapshot current,
    mayLowerThreshold rules 128 current snapshot)

example :
    routeChecks [] false = (false, false, false) ∧
    routeChecks [] true = (true, true, true) ∧
    routeChecks [.impossible, .outstanding] true = (false, false, false) ∧
    routeChecks [.landed 254 true, .outstanding] true = (false, false, false) ∧
    routeChecks [.impossible] false = (false, false, false) ∧
    routeChecks [.landed 254 false] false = (false, false, false) ∧
    routeChecks [.impossible, .impossible] true = (true, true, true) ∧
    routeChecks [.impossible, .landed 255 true] true = (true, true, true) ∧
    routeChecks [.landed 256 true, .impossible] true = (true, false, false) := by
  decide +kernel

-- RECOV-8-21.w. A failed recheck does not authorize new messages. Until the first
-- candidate commit, only an abandonment with all three confirmations lifts the freeze.
example : step .idle (.schedule current) = some .scheduled ∧
    step .scheduled (.execute none) = none ∧
    step .scheduled (issue six [.forfeit 3]) = none ∧
    step .scheduled .candidateCommit = none ∧
    step .scheduled (.execute current) = some .lowered ∧
    step .lowered (update []) = none ∧
    step .lowered (issue six [.forfeit 3]) = none ∧
    step .lowered (.abandon false true true) = none ∧
    step .lowered (.abandon true false true) = none ∧
    step .lowered (.abandon true true false) = none ∧
    step .lowered (.abandon true true true) = some .idle ∧
    step .scheduled (.abandon true true true) = some .idle ∧
    step .lowered .candidateCommit = some .idle := by decide +kernel

-- COMM-4.3-19. At 258 the anchor again proves the maximum and fallback signs.
-- The decision at 257 still determines the signers of 259.
private def signersDuringAbandonment : Option (List (List Hash)) := do
  let stored := L2StakingProtocol.snapshotWords (initialStore config [30, 30, 30, 20]).snapshot
  let keys := [compressedKey 2 6]
  let origin : GenerationOrigin := ⟨0, 1, 0, 0, ⟨1152⟩⟩
  let inputAt : Nat → Option DecisionInput := fun h ↦
    let threshold := if h == 257 then 90 * unit else forceFallback
    some ⟨{ stored with heightWord := h }, ⟨threshold, 0⟩, keys⟩
  [258, 259, 260].mapM fun height ↦ do
    return (← signingSet rules origin keys inputAt height).map (·.key)

example : signersDuringAbandonment =
    some [[compressedKey 2 6], [1, 2, 3, 4].map (compressedKey 2), [compressedKey 2 6]] := by
  decide +kernel

end Etna.HandoverRegression
