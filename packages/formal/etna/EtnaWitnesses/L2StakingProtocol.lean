import EtnaProofs.L2StakingProtocol

namespace Etna.Design.L2StakingProtocol.Tests

open PerBlockCommittee (compressedKey forceFallback)
open ValidatorState (CommitState)

private def initialKey : Hash := compressedKey 2 1
private def laterKey : Hash := compressedKey 2 2
private def candidateKey : Hash := compressedKey 2 3

private def rules : PerBlockCommittee.Rules where
  validPoint := fun _ ↦ true
  hashFallbackKeys := fun keys ↦ (keys.map (· % limit256)).sum

private def address : Hash → Nat := (· % limit256)

private def initialInbox : Inbox :=
  { owner := 20, settings := ⟨[initialKey], 1, 1⟩, timing := ⟨1152⟩ }

private def switchKey (inbox : Inbox) : Option Inbox := do
  let settings ← setFallbackKeys rules inbox.owner inbox.owner inbox.settings [laterKey]
  return { inbox with settings }

-- A landing outside this slice advances c from S = 100 to 111.
private def landed : Option Inbox := do
  let started ← start initialInbox 100 20 200 1
  let changed ← switchKey started
  return { changed with timing := ⟨1800⟩, checkpoint := 111 }

private def restarted : Option Inbox := do
  let inbox ← landed
  recoverWithFallback inbox 20 27 270 ⟨111, 0, 280, 0⟩

-- The start write sets c to S. An authorization naming an earlier c fails after the landing.
example : ((start initialInbox 100 20 200 1).map Inbox.checkpoint,
    (do let inbox ← landed; recoverWithFallback inbox 20 27 270 ⟨100, 0, 280, 0⟩)) =
    (some 100, none) := by decide

-- Recovery latches the fallback hash in the new origin at c and keeps the old origin.
example : (do
    let inbox ← restarted
    let startOrigin ← inbox.originAt 0
    let recoveryOrigin ← inbox.originAt 1
    return (startOrigin.fallbackKeysHash, recoveryOrigin.fallbackKeysHash,
      recoveryOrigin.height, recoveryOrigin.l1Block, inbox.settings.minTotalStake,
      inbox.recoveryNonce)) = some (1, 2, 111, 27, forceFallback, 1) := by decide

-- An upgrade changes the next record and leaves the running generation fixed.
example : (do
    let started ← start initialInbox 100 20 200 1
    let updated := { started with timing := ⟨1800⟩ }
    let inbox ← restarted
    let old ← inbox.originAt 0
    let new ← inbox.originAt 1
    return ((initialInbox.scheduleMaxAnchorAge, updated.scheduleMaxAnchorAge,
      inbox.scheduleMaxAnchorAge),
      (anchorFresh old 1252 100, anchorFresh old 1253 100, anchorFresh new 1253 100))) =
    some ((some 1152, some 1152, some 1800), (true, false, true)) :=
  by decide

example : start initialInbox 100 0 200 1 = none ∧
    start initialInbox 100 limit48 200 1 = none ∧
    start { initialInbox with timing := ⟨1151⟩ } 100 20 200 1 = none := by decide

private def withSchedule (rules : Nat) : Option Inbox := do
  let inbox ← landed
  recover { inbox with schedule := ⟨1, 2, 400, 500⟩ } 20 27 270 ⟨111, 0, 270, rules⟩

example : (withSchedule 0).map Inbox.schedule = some ⟨1, 2, 400, 0⟩ ∧
    (withSchedule 3).map Inbox.schedule = some ⟨3, 3, 0, 0⟩ ∧
    withSchedule 2 = none ∧ withSchedule 4 = none := by decide

private def running (schedule : RulesSchedule := ⟨1, 1, 0, 0⟩) : Inbox :=
  { (start initialInbox 100 20 200 1).getD initialInbox with schedule }

-- A new time is at least maxAnchorAge = 1152 away, and a pending one can move only while it is
-- farther away than that. The ruleset advances by at most one.
example :
    scheduleRules running 20 0 2 2151 1000 = none ∧
    scheduleRules running 20 0 2 2152 1000 = some ⟨1, 2, 2152, 0⟩ ∧
    scheduleRules (running ⟨1, 2, 2152, 0⟩) 20 0 2 3000 1000 = none ∧
    scheduleRules (running ⟨1, 2, 2153, 0⟩) 20 0 3 3000 1000 = some ⟨1, 3, 3000, 0⟩ ∧
    scheduleRules (running ⟨1, 2, 2152, 0⟩) 20 0 3 4000 2152 = some ⟨2, 3, 4000, 0⟩ ∧
    scheduleRules running 20 0 3 2152 1000 = none ∧
    scheduleRules running 21 0 2 2152 1000 = none ∧
    scheduleRules running 20 1 2 2152 1000 = none := by decide
example :
    scheduleStop running 20 0 2151 1000 = none ∧
    scheduleStop running 20 0 2152 1000 = some ⟨1, 1, 0, 2152⟩ ∧
    scheduleStop (running ⟨1, 1, 0, 2152⟩) 20 0 0 1000 = none ∧
    scheduleStop (running ⟨1, 1, 0, 2153⟩) 20 0 0 1000 = some ⟨1, 1, 0, 0⟩ := by decide

private def startOrigin : PerBlockCommittee.GenerationOrigin := ⟨100, 20, 200, 1, ⟨1152⟩⟩
private def scheduled : Inbox := running ⟨1, 2, 2153, 2153⟩

-- A block at 2152 may use the anchor at 1000 or the one at 1001, after the owner's two calls.
example : scheduled.schedule.rulesetAt 2152 = running.schedule.rulesetAt 2152 ∧
    scheduled.schedule.stopsAfter 2152 = running.schedule.stopsAfter 2152 :=
  have rulesCall : CallsBetween 1000 1001 running (running ⟨1, 2, 2153, 0⟩) :=
    .rulesCall (inbox := running) (caller := 20) (expected := 0) (rules := 2) (time := 2153)
      (timestamp := 1001) .refl (by decide) (by decide) (by decide)
  have calls : CallsBetween 1000 1001 running scheduled :=
    .stopCall (inbox := running ⟨1, 2, 2153, 0⟩) (caller := 20) (expected := 0) (time := 2153)
      (timestamp := 1001) rulesCall (by decide) (by decide) (by decide)
  fresh_anchors_agree_on_schedule (origin := startOrigin) (generation := 0) (by decide) (by decide)
    (by decide) (by decide) (by decide) calls

-- One second later the anchor at 1000 is stale, and the two anchors disagree on both.
example : anchorFresh startOrigin 2153 1000 = false ∧
    running.schedule.rulesetAt 2153 = 1 ∧ scheduled.schedule.rulesetAt 2153 = 2 ∧
    running.schedule.stopsAfter 2153 = false ∧ scheduled.schedule.stopsAfter 2153 = true := by
  decide

-- The matching nonce authorizes one recovery even when c stays fixed.
example : (do
    let inbox ← restarted
    let next ← recover inbox 20 limit48 limit48 ⟨111, 1, limit48, 0⟩
    return (next.generation, next.recoveryNonce, next.checkpoint)) =
    some (some 2, 2, 111) := by decide

-- Slot 258 can store a recovery block number that no uint48 anchor can reach.
example (bytes : List UInt8) (header : PerBlockCommittee.ExtraData)
    (decoded : PerBlockCommittee.decodeExtraData bytes = some header) :
    anchorFitsOrigin ⟨111, limit48, limit48, 2, ⟨1800⟩⟩ 112 header.anchorNumber true = false := by
  apply Bool.eq_false_iff.mpr
  intro accepted
  exact Nat.lt_irrefl limit48 (anchor_origin_fits decoded accepted)

example :
    let origin : PerBlockCommittee.GenerationOrigin := ⟨111, limit48 - 1, limit48, 2, ⟨1800⟩⟩
    let header : PerBlockCommittee.ExtraData := ⟨2, limit48 - 1, 0⟩
    PerBlockCommittee.decodeExtraData (PerBlockCommittee.encodeExtraData header) = some header ∧
      anchorFitsOrigin origin 112 header.anchorNumber true = true := by decide +kernel

example : (do
    let inbox ← landed
    let advanced ← invalidateRecoveryNonce inbox 20 0
    recover advanced 20 27 270 ⟨111, 0, 280, 0⟩) = none := by decide

example : start { initialInbox with timing := ⟨limit48⟩ } 100 20 200 1 = none :=
  by decide

example : (do
    let inbox ← restarted
    recoverWithFallback inbox 20 28 271 ⟨111, 0, 280, 0⟩) = none := by decide

example : (do
    let inbox ← restarted
    let origin ← inbox.originAt 1
    return (anchorFitsOrigin origin 112 26 true, anchorFitsOrigin origin 112 27 false,
      anchorFitsOrigin origin 112 27 true, anchorFitsOrigin origin 113 27 false)) =
    some (false, false, true, true) := by decide

private def stakeFloor : Nat := 10^27 / 2

private def stakeConfig : L2Staking.Config :=
  ⟨2, stakeFloor, stakeFloor, 3, 9, 1000, 302529, 100, 21, 20, 1000, 0⟩

private def adapters : L2Staking.Adapters :=
  ⟨fun _ _ _ ↦ true, fun _ _ _ ↦ none, fun _ ↦ true⟩

private def bytesBE (width value : Nat) : List UInt8 :=
  (List.range width).reverse.map fun i ↦ UInt8.ofNat (value / 256 ^ i)

/-- The 29-byte header field of ENC-A-10, with anchor number 20. -/
private def extraData (generation missBitmap : Nat) : List UInt8 :=
  100 :: bytesBE 6 generation ++ bytesBE 6 20 ++ bytesBE 16 missBitmap

private def register : Option L2Staking.State := do
  let r ← L2Staking.execute (L2Staking.State.empty stakeConfig) adapters ⟨100, 200, 1, false⟩
    (.register ⟨3, 2, candidateKey % limit256⟩ stakeFloor 0)
  return r.state

private def finalizeFirst (stakingCall : StakingCallOutcome) (bitmap : Nat) : Option CommitState := do
  let inbox ← start initialInbox 100 20 200 1
  let inbox ← switchKey inbox
  let origin ← inbox.originAt 0
  let validators ← genesisValidators rules address origin [initialKey]
  let staking ← register
  let result ← blockStart rules staking origin validators 0
    ⟨extraData 0 bitmap, inbox.settings.anchor, inbox.settings.keys, [], stakingCall⟩
  advanceValidators address validators result.target

private def setKeys (validators : CommitState) : List Nat × List Nat :=
  (validators.current.map (·.key), validators.next.map (·.key))

-- At H=101 the first committee update leaves 102 on the fixed origin keys.
-- The newly written candidate, or the anchor's fallback on failure, signs 103.
example : (finalizeFirst .applied 0).map setKeys = some ([initialKey], [candidateKey]) := by decide +kernel
example : (finalizeFirst .reverted 0).map setKeys = some ([initialKey], [laterKey]) := by decide +kernel
example : (finalizeFirst .noCode 0).map setKeys = some ([initialKey], [laterKey]) := by decide +kernel
example : (finalizeFirst .executionFault 0).isNone = true := by decide +kernel
example : (finalizeFirst .applied 1).isNone = true := by decide +kernel

private def firstStart (chainGeneration : Nat) (header : List UInt8) : Option Nat := do
  let inbox ← start initialInbox 100 20 200 1
  let origin ← inbox.originAt 0
  let validators ← genesisValidators rules address origin [initialKey]
  let staking ← register
  let result ← blockStart rules staking origin validators chainGeneration
    ⟨header, inbox.settings.anchor, inbox.settings.keys, [], .applied⟩
  return result.staking.generation

-- The header's generation must equal the chain's, and the field must decode.
example : firstStart 3 (extraData 3 0) = some 3 ∧ firstStart 2 (extraData 3 0) = none ∧
    firstStart 3 ((extraData 3 0).take 28) = none ∧
    firstStart 3 (99 :: (extraData 3 0).drop 1) = none := by decide +kernel

-- A failed call can leave a candidate written outside onBlockStart by upgraded code.
-- A no-code call that deletes touched genesis storage removes that opening instead.
private def blockStartWithPrewrittenSnapshot (outcome : StakingCallOutcome) :
    Option (Nat × List Hash) := do
  let inbox ← start initialInbox 100 20 200 1
  let origin ← inbox.originAt 0
  let validators ← genesisValidators rules address origin [initialKey]
  let staking ← register
  let staking := L2Staking.onBlockStart staking 101 L2Staking.systemCaller 0 0 true
  let result ← blockStart rules staking origin validators 0
    ⟨extraData 0 0, inbox.settings.anchor, inbox.settings.keys, [], outcome⟩
  return (result.staking.snapshot.height, result.target.map (·.key))

example : blockStartWithPrewrittenSnapshot .reverted = some (101, [candidateKey]) ∧
    blockStartWithPrewrittenSnapshot .noCode = some (101, [candidateKey]) ∧
    blockStartWithPrewrittenSnapshot .noCodeDeletedEmptyAccount = some (0, [initialKey]) :=
  by decide +kernel

private def fallbackKeys : List Hash := [initialKey, laterKey, candidateKey, compressedKey 2 4]

private def checkpointWithMiss : Option L2Staking.State := do
  let registered ← register
  return L2Staking.onBlockStart registered 100 L2Staking.systemCaller 0 1 true

private def seatZeroMisses (state : L2Staking.State) : Option Nat :=
  (L2Staking.liveSeat state 0).map L2Staking.LiveSeat.misses

private def recoveryMissCounts (firstCall : StakingCallOutcome) (miss : Bool) :
    Option (Option Nat × Option Nat × Bool) := do
  let keys := fallbackKeys
  let origin : PerBlockCommittee.GenerationOrigin :=
    ⟨100, 20, 200, rules.hashFallbackKeys keys, ⟨1152⟩⟩
  let settings : FallbackSettings := ⟨keys, rules.hashFallbackKeys keys, stakeFloor⟩
  let validators ← genesisValidators rules address origin keys
  let checkpoint ← checkpointWithMiss
  let first ← blockStart rules checkpoint origin validators 1
    ⟨extraData 1 0, settings.anchor, keys, [], firstCall⟩
  let validators ← advanceValidators address validators first.target
  let flags := validators.last.map fun member ↦
    if miss && member.key == candidateKey then 1 else PerBlockCommittee.commitFlag
  let second ← blockStart rules first.staking origin validators 1
    ⟨extraData 1 (if miss then 1 else 0), settings.anchor, keys, flags, .applied⟩
  return (seatZeroMisses first.staking, seatZeroMisses second.staking,
    decide (first.staking = checkpoint))

-- A reverted or no-code first call preserves the entire modeled staking state.
-- The next applied call uses the fallback key's LastCommit flag.
example : recoveryMissCounts .applied true = some (some 0, some 1, false) ∧
    recoveryMissCounts .reverted false = some (some 1, some 0, true) ∧
    recoveryMissCounts .reverted true = some (some 1, some 2, true) ∧
    recoveryMissCounts .noCode true = some (some 1, some 2, true) := by decide +kernel

private def reseatBeforeRetry : Option (Option Nat × Option Nat × Option Nat) := do
  let checkpoint ← checkpointWithMiss
  let reverted := L2Staking.onBlockStart checkpoint 101 L2Staking.systemCaller 1 0 false
  let exited ← L2Staking.execute reverted adapters ⟨101, 201, 1, false⟩ (.requestExit 0)
  let reseated ← L2Staking.execute exited.state adapters ⟨101, 201, 4, false⟩
    (.register ⟨4, 2, 4⟩ stakeFloor 0)
  return (seatZeroMisses reverted, L2Staking.bondInSeat reseated.state 0,
    seatZeroMisses reseated.state)

-- A new occupant starts at zero even before the first applied call in the new generation.
example : reseatBeforeRetry = some (some 1, some 1, some 0) := by decide +kernel

private def finalizeSecond (miss : Bool) (startHeight : Nat := 100)
    (fallbackKey : Hash := laterKey) :
    Option ((List Nat × List Nat) × Option Nat) := do
  let keys := fallbackKeys
  let origin : PerBlockCommittee.GenerationOrigin :=
    ⟨startHeight, 20, 200, rules.hashFallbackKeys keys, ⟨1152⟩⟩
  let settings : FallbackSettings :=
    ⟨[fallbackKey], rules.hashFallbackKeys [fallbackKey], stakeFloor⟩
  let validators ← genesisValidators rules address origin keys
  let config := { stakeConfig with missLimit := 1, missReleaseLimit := 1 }
  let registered ← L2Staking.execute (L2Staking.State.empty config) adapters ⟨startHeight, 200, 1, false⟩
    (.register ⟨3, 2, candidateKey % limit256⟩ (2 * stakeFloor) 0)
  let first ← blockStart rules registered.state origin validators 0
    ⟨extraData 0 0, settings.anchor, settings.keys, [], .applied⟩
  let validators ← advanceValidators address validators first.target
  let flags := validators.last.map fun member ↦
    if miss && member.key == candidateKey then 1 else PerBlockCommittee.commitFlag
  let second ← blockStart rules first.staking origin validators 0
    ⟨extraData 0 (if miss then 1 else 0), settings.anchor, settings.keys, flags, .applied⟩
  let advanced ← advanceValidators address validators second.target
  return (setKeys advanced, L2Staking.seatForKey second.staking 3)

-- A release changes the live seat immediately. At H=102 the old full store still
-- selects the candidate for H+2. At H=128 the same release enters the new snapshot.
example : finalizeSecond true = some (([candidateKey], [candidateKey]), none) := by decide +kernel
example : finalizeSecond true 126 = some (([candidateKey], [laterKey]), none) := by decide +kernel
example : finalizeSecond false 126 = some (([candidateKey], [candidateKey]), some 0) := by decide +kernel
-- A released bond's key can still sign H+2 as a fallback key.
example : finalizeSecond true 126 candidateKey = some (([candidateKey], [candidateKey]), none) := by decide +kernel

private def penaltyUpdates (stake : Nat) (previousCallApplied : Bool := true) :
    Option (Nat × List ValidatorState.Validator) := do
  let config := { stakeConfig with missLimit := 1 }
  let registered ← L2Staking.execute (L2Staking.State.empty config) adapters
    ⟨99, 199, 1, false⟩ (.register ⟨3, 2, candidateKey % limit256⟩ stake 0)
  let stored := L2Staking.onBlockStart registered.state 126 L2Staking.systemCaller 0 0 true
  let before := L2Staking.onBlockStart stored 127 L2Staking.systemCaller 0 0 previousCallApplied
  let after := L2Staking.onBlockStart before 128 L2Staking.systemCaller 0 1 true
  let settings : FallbackSettings := ⟨[laterKey], 2, stakeFloor⟩
  let next ← PerBlockCommittee.decision rules 127 (snapshotWords before.snapshot)
    settings.anchor settings.keys
  let target ← PerBlockCommittee.decision rules 128 (snapshotWords after.snapshot)
    settings.anchor settings.keys
  return (after.snapshot.totalStake,
    ValidatorState.changesFor (cometValidators address next) (cometValidators address target))

-- Hold the anchor settings fixed and keep the candidate usable on both heights.
-- At the boundary a penalty changes the snapshot total even if both snapshots yield the same voting power.
example : penaltyUpdates (5 * stakeFloor / 4) = some (9 * stakeFloor / 8, []) ∧
    penaltyUpdates (2 * stakeFloor) = some (9 * stakeFloor / 5, [⟨candidateKey, 3, 1⟩]) := by
  decide +kernel

-- After a reverted H-1 call, unchanged candidate power still allows a switch from fallback.
example : penaltyUpdates (5 * stakeFloor / 4) false =
    some (9 * stakeFloor / 8, [⟨candidateKey, 3, 1⟩, ⟨laterKey, 2, 0⟩]) := by decide +kernel

private def fallbackMissCounts (childCall : StakingCallOutcome) :
    Option (List (List Nat) × List (Option Nat)) := do
  let keys := fallbackKeys
  let origin : PerBlockCommittee.GenerationOrigin :=
    ⟨100, 20, 200, rules.hashFallbackKeys keys, ⟨1152⟩⟩
  let floor := 10^27 / 4
  let config := { stakeConfig with nMax := 4, minStake := floor, vpUnit := floor }
  let settings : FallbackSettings := ⟨[laterKey], 2, floor⟩
  let start ← genesisValidators rules address origin keys
  let registered ← ([3, 1, 2, 4] : List Nat).foldlM (fun staking key ↦ do
    let result ← L2Staking.execute staking adapters ⟨100, 200, key, false⟩
      (.register ⟨key, 2, key⟩ floor 0)
    return result.state) (L2Staking.State.empty config)
  let step := fun (prior : L2Staking.State × CommitState) (call : StakingCallOutcome)
      (bitmap : Nat) => do
    let (staking, validators) := prior
    let flags := if validators.height = origin.height then [] else
      validators.last.map fun member ↦
        if bitmap = 1 && member.key == candidateKey then 1 else PerBlockCommittee.commitFlag
    let result ← blockStart rules staking origin validators 0
      ⟨extraData 0 bitmap, settings.anchor, settings.keys, flags, call⟩
    let advanced ← advanceValidators address validators result.target
    return (result.staking, advanced)
  let h101 ← step (registered, start) .applied 0
  let h102 ← step h101 .applied 1
  let h103 ← step h102 .reverted 0
  let h104 ← step h103 .reverted 0
  let h105 ← step h104 .applied 1
  let h106 ← step h105 childCall 0
  let h107 ← step h106 .applied 0
  let signers := fun (validators : CommitState) ↦ validators.last.map (·.key)
  return ([signers h105.2, signers h106.2, signers h107.2],
    [seatZeroMisses h105.1, seatZeroMisses h106.1, seatZeroMisses h107.1])

-- The first fallback block counts its candidate parent's miss. A fallback parent's zero bit
-- resets the count only if the call applies, including on the first block back on the candidate.
example :
    let signers := [[laterKey], [laterKey], [1, 2, 3, 4].map (compressedKey 2)]
    fallbackMissCounts .applied = some (signers, [some 2, some 0, some 0]) ∧
    fallbackMissCounts .reverted = some (signers, [some 2, some 2, some 0]) ∧
    fallbackMissCounts .noCode = some (signers, [some 2, some 2, some 0]) := by
  decide +kernel

example :
    (validUnsettled 0, validUnsettled 262144, validUnsettled 262145,
      withinUnsettled 151200 100 151300, withinUnsettled 151200 100 151301,
      { stakeConfig with withdrawalDelay := 302528 }.valid 151200 151200,
      stakeConfig.valid 151200 151200) =
    (false, true, false, true, false, false, true) := by decide

/-! ### The committee that a full store records -/

/-- Accepts exactly the keys of `ValidRegistration`. -/
private def strictAdapters : L2Staking.Adapters :=
  { adapters with registerOK := fun _ key _ ↦ decide (key.ckX < limit256 ∧
      PerBlockCommittee.validKey rules (compressedKey key.ckPrefix key.ckX) = true ∧
      key.ckAddr = address (compressedKey key.ckPrefix key.ckX)) }

private theorem strict_registration : ValidRegistration rules strictAdapters address :=
  fun _ _ _ accepted ↦ of_decide_eq_true accepted

private def unit : Nat := 867361738
private def unitConfig : L2Staking.Config := { stakeConfig with minStake := unit, vpUnit := unit }

/-- Two bonds register at 100, and the block start of 101 makes a full store. -/
private def storedLedger (adapters : L2Staking.Adapters) (first second : L2Staking.Key × Nat) :
    L2Staking.State :=
  L2Staking.runCalls adapters (L2Staking.State.empty unitConfig)
    [(100, .transaction 200 1 (.register first.1 first.2 0)),
      (100, .transaction 200 2 (.register second.1 second.2 0)), (101, .blockStart 0 0 true)]

/-- The whole supply is staked at the lowest vp_unit. -/
private def fullSupply : L2Staking.State :=
  storedLedger strictAdapters (⟨3, 2, 3⟩, taikoSupply - unit) (⟨2, 2, 2⟩, unit)

-- Every premise of snapshot_forms_committee holds, and the total power is within the limit.
example :
    PerBlockCommittee.usableCandidate rules fullSupply.snapshot.height taikoSupply
      (snapshotWords fullSupply.snapshot) = some (snapshotMembers fullSupply.snapshot) :=
  (snapshot_forms_committee (s := fullSupply) (unsettled := 151200) (evidenceWindow := 151200)
    strict_registration ⟨unitConfig, _, rfl⟩ (by decide +kernel) (by decide +kernel)
    (by decide +kernel)).2 taikoSupply (by decide +kernel)
example : fullSupply.snapshot.height = 101 ∧ fullSupply.snapshot.totalStake = taikoSupply ∧
    snapshotMembers fullSupply.snapshot =
      [⟨candidateKey, taikoSupply / unit - 1⟩, ⟨laterKey, 1⟩] ∧
    taikoSupply / unit ≤ PerBlockCommittee.maxPower := by decide +kernel

/-- One vp_unit more than the limit's power is staked, which takes a larger supply. -/
private def largerSupply : L2Staking.State :=
  storedLedger strictAdapters (⟨3, 2, 3⟩, PerBlockCommittee.maxPower * unit) (⟨2, 2, 2⟩, unit)

-- With a supply above 10^27 the same ledger records powers [maxPower, 1], which is no valid set.
example : (snapshotMembers largerSupply.snapshot).map (·.power) =
      [PerBlockCommittee.maxPower, 1] ∧
    taikoSupply < largerSupply.snapshot.totalStake ∧
    PerBlockCommittee.candidateMembers rules (snapshotWords largerSupply.snapshot).seats = none := by
  decide +kernel

-- An adapter that takes one compressed key under two ckAddrs seats it twice, also no valid set.
example :
    let twice := storedLedger adapters (⟨3, 2, 3⟩, unit) (⟨4, 2, 3⟩, unit)
    snapshotMembers twice.snapshot = [⟨candidateKey, 1⟩, ⟨candidateKey, 1⟩] ∧
    PerBlockCommittee.candidateMembers rules (snapshotWords twice.snapshot).seats = none := by
  decide +kernel

end Etna.Design.L2StakingProtocol.Tests
