import EtnaProofs.Handover

namespace Etna.HandoverRegression
open Design Design.Handover Design.PerBlockCommittee

private def rules : Rules := ⟨fun _ ↦ true, fun _ ↦ 0⟩

private def observed (powers : List Nat) (store : Nat := 256) : Observation where
  snapshot :=
    { height := store + 1, lastFullStoreHeight := store, totalStake := powers.sum,
      seats := powers.zipIdx.map (fun (p, i) ↦ some ⟨2, i, p⟩) ++
        List.replicate (128 - powers.length) none }
  ready := fun _ ↦ true
  controller := id

private def six := observed [1, 1, 1, 1, 1, 1]
private def offlineFirstTwo (key : Hash) : Bool := decide (2 ≤ key % limit256)

-- RECOV-8-21.j to 21.l. A transaction in the store block is too late for that store.
-- Two of eight keys can carry exactly one third of the recorded power.
private def changed : Observation :=
  { observed [2, 2, 1, 1, 1, 1, 2, 2] 384 with ready := offlineFirstTwo }

example : check rules 256 (some six) = false ∧ check rules 255 (some six) = true ∧
    check rules 255 (some changed) = false ∧
    check rules 255 (some { six with controller := fun k ↦ (k % limit256) / 2 }) = false := by
  decide +kernel

-- A newer snapshot, missing evidence or a failed scheduling check can each defer handover.
example : mayLowerThreshold rules 255 (some six) (some changed) = false ∧
    mayLowerThreshold rules 255 (some six) none = false ∧
    mayLowerThreshold rules 255 none (some six) = false ∧
    mayLowerThreshold rules 255 (some six) (some { six with ready := fun k ↦ k != compressedKey 2 0 })
      = true := by decide +kernel

-- RECOV-8-20.f. The margin at the previous full store does not include later top-ups.
private def unit : Nat := 10^23
private def config : L2Staking.Config := ⟨6, 10 * unit, unit, 1, 1, 100, 302529, 100, 21, 20, 1000⟩
private def adapters : L2Staking.Adapters :=
  ⟨fun _ _ _ ↦ true, fun _ _ ↦ none, fun _ ↦ true⟩

private def afterRelease (topUp : Nat) : Nat × Nat × Option (List Nat) :=
  let regs := (List.range 6).map fun i ↦
    (127, L2Staking.Call.transaction 227 (i+1) (.register ⟨i+1, 2, i+1⟩ (10 * unit) 0))
  let old := L2Staking.runCalls adapters (L2Staking.State.empty config)
    (regs ++ [(128, .blockStart 0 0 true)])
  let changes := if topUp = 0 then []
    else [(200, L2Staking.Call.transaction 300 2 (.topUp 1 topUp))]
  let next := L2Staking.runCalls adapters old (changes ++ [(256, .blockStart 0 1 true)])
  let target := decision rules 256 (L2StakingProtocol.snapshotWords next.snapshot)
    ⟨55 * unit, 0⟩ [compressedKey 2 7]
  (old.snapshot.totalStake, next.snapshot.totalStake, target.map (fun ms ↦ ms.map Member.power))

example : afterRelease 0 = (60 * unit, 50 * unit, some [1]) ∧
    afterRelease (6 * unit) = (60 * unit, 56 * unit, some [16, 10, 10, 10, 10]) := by
  decide +kernel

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

end Etna.HandoverRegression
