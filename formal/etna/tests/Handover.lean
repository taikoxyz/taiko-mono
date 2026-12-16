import EtnaProofs.Handover

namespace Etna.HandoverRegression
open Design Design.Handover Design.PerBlockCommittee

private def rules : Rules := ⟨fun _ ↦ true, fun _ ↦ 0⟩

private def observed (powers : List Nat) (store : Nat := 256) : Observation where
  snapshot :=
    { height := store + 1, lastFullStoreHeight := store, totalStake := powers.sum,
      seats := powers.zipIdx.map (fun (p, i) ↦ some ⟨2, i, p⟩) ++
        List.replicate (128 - powers.length) none }
  lastRelease := some 255
  pending := false
  ready := fun _ ↦ true
  controller := id

private def six := observed [1, 1, 1, 1, 1, 1]
private def offlineFirstTwo (key : Hash) : Bool := decide (2 ≤ key % limit256)

-- RECOV-8-21.j to 21.l. A release in the store block is too late for that store.
-- Two of eight keys can carry exactly one third of the recorded power.
private def changed : Observation :=
  { observed [2, 2, 1, 1, 1, 1, 2, 2] 384 with ready := offlineFirstTwo }

example : check rules 128 (some { six with lastRelease := some 256 }) = false ∧
    check rules 128 (some six) = true ∧ check rules 128 (some changed) = false ∧
    check rules 128 (some { six with pending := true }) = false ∧
    check rules 128 (some { six with controller := fun k ↦ (k % limit256) / 2 }) = false := by
  decide +kernel

-- A newer snapshot, a stale store, an outstanding message, missing evidence or a failed
-- scheduling check can each defer handover. A later full store passes both checks again.
private def fresh : Observation := { observed [1, 1, 1, 1, 1, 1] 384 with lastRelease := some 256 }

example : mayLowerThreshold rules 128 (some six) (some changed) = false ∧
    mayLowerThreshold rules 128 (some six) none = false ∧
    mayLowerThreshold rules 128 none (some six) = false ∧
    mayLowerThreshold rules 128 (some { six with lastRelease := some 256 }) (some six) = false ∧
    mayLowerThreshold rules 128 (some six) (some { six with lastRelease := some 257 }) = false ∧
    mayLowerThreshold rules 128 (some { six with pending := true }) (some six) = false ∧
    mayLowerThreshold rules 128 (some six) (some { six with pending := true }) = false ∧
    mayLowerThreshold rules 128 (some fresh) (some { fresh with pending := true }) = false ∧
    mayLowerThreshold rules 128 (some fresh) (some fresh) = true ∧
    mayLowerThreshold rules 128 (some six) (some { six with ready := fun k ↦ k != compressedKey 2 0 })
      = true := by decide +kernel

-- RECOV-8-21.p and 21.q. Without a release, the generation boundary still applies.
private def unchanged : Observation := { six with lastRelease := none }

example : check rules 256 (some unchanged) = false ∧
    mayLowerThreshold rules 255 (some unchanged) (some unchanged) = true ∧
    check rules 128 (some (observed [1, 1, 1])) = false ∧
    check rules 128 (some (observed [1, 1, 1, 1])) = true := by decide +kernel

-- RECOV-8-20.f and 20.l. The margin at the previous full store excludes later top-ups.
private def unit : Nat := 10^23
private def config : L2Staking.Config := ⟨6, 10 * unit, unit, 1, 1, 100, 302529, 100, 21, 20, 1000⟩
private def adapters : L2Staking.Adapters :=
  ⟨fun _ _ _ ↦ true, fun _ _ ↦ none, fun _ ↦ true⟩

private def initialStore (cfg : L2Staking.Config) (stakes : List Nat) : L2Staking.State :=
  let regs := stakes.zipIdx.map fun (stake, i) ↦
    (127, L2Staking.Call.transaction 227 (i+1) (.register ⟨i+1, 2, i+1⟩ (stake * unit) 0))
  L2Staking.runCalls adapters (L2Staking.State.empty cfg)
    (regs ++ [(128, .blockStart 0 0 true)])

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

-- RECOV-8-21 checks the stored candidate. Four independent parties hold 30, 30, 30 and 20,
-- and one with 30 is offline. A raise to 30 in the block of the full store at 128 releases
-- the ready party with 20. The DAO takes the release height from the call's events.
private def online (key : Hash) : Bool := key != compressedKey 2 1

private def seen (state : L2Staking.State) (lastRelease : Option Nat) (pending : Bool) :
    Observation := ⟨state.snapshot, lastRelease, pending, online, id⟩

-- Permits without the raise, with the raise outstanding at execution, after it without its
-- release height as the forfeiture-only check saw it, and after it with that height.
-- The store at 256 is fresh, but only 60 of its 90 units are ready. Its check fails and
-- the ready votes cannot commit.
private def handoverAfterRaise : Option (Option Nat × List Bool × Bool × Nat × Nat × Bool) := do
  let scheduled := initialStore config [30, 30, 30, 20]
  let raised ← L2Staking.execute scheduled adapters ⟨128, 228, config.dao, false⟩
    (.setMinStake (30 * unit))
  let release := if raised.minStakeEvents.any (· matches .seatReleased ..) then some 128 else none
  let before := L2Staking.onBlockStart raised.state 129 L2Staking.systemCaller 0 0 true
  let stored := L2Staking.onBlockStart before 256 L2Staking.systemCaller 0 0 true
  let permit := mayLowerThreshold rules 0 (some (seen scheduled none false))
  let permits := [seen scheduled none false, seen scheduled none true, seen before none false,
    seen before release false].map fun o ↦ permit (some o)
  let target ← decision rules 256 (L2StakingProtocol.snapshotWords stored.snapshot)
    ⟨90 * unit, 0⟩ [compressedKey 2 6]
  let voters := target.filter fun m ↦ online m.key
  let blockId : PerBlockGuest.BlockId := ⟨7, 1, 8⟩
  let votes := voters.map fun m ↦ ⟨m.key, 2, 258, 0, some blockId, 0, []⟩
  let commit := PerBlockGuest.validCommit rules (fun _ _ ↦ true) "chain" 258 7 target
    ⟨258, 0, blockId, votes⟩
  return (release, permits, check rules 0 (some (seen stored release false)),
    PerBlockGuest.votingPower voters, PerBlockGuest.votingPower target, commit)

example : handoverAfterRaise =
    some (some 128, [true, false, true, false], false, 60, 90, false) := by decide +kernel

end Etna.HandoverRegression
