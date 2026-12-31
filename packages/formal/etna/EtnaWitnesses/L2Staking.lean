import EtnaProofs.L2Staking

open Etna.Design (limit48 limit256)
open Etna.Design.L2Staking

namespace Etna.Design.L2Staking.Tests

-- Small balances keep the seat and rounding cases readable. Validate deployment units separately.
def config : Config := ⟨2, 10, 3, 2, 5, 2000, 5, 2000, 99, 9, 2500, 0⟩
def deployment : Config :=
  { config with minStake := 10^24, vpUnit := 867361738, withdrawalDelay := 139 }

example : deployment.valid 5 5 = true := by decide +kernel
example : deployment.valid 5 6 = false := by decide +kernel
example : ({ deployment with minStake := deployment.vpUnit - 1 }).valid 5 5 = false :=
  by decide +kernel
example : ({ deployment with missLimit := 0 }).valid 5 5 = false := by decide +kernel
example : ({ deployment with missReleaseLimit := 1 }).valid 5 5 = false := by decide +kernel
example : ({ deployment with missReleaseLimit := 65536 }).valid 5 5 = false := by decide +kernel
example : ({ deployment with missLimit := 65535, missReleaseLimit := 65535 }).valid 5 5 = true :=
  by decide +kernel

def auth : Adapters :=
  { registerOK := fun caller _ proof ↦ caller == proof
    recoverVote := fun _ _ sig ↦ some sig
    transfersOK := fun _ ↦ true }

def rejectTransfers : Adapters := { auth with transfersOK := fun _ ↦ false }

def atBlock (height caller : Nat) : Context := ⟨height, 100 + height, caller, false⟩

def after (s : State) (ctx : Context) (act : Action) : State :=
  ((execute s auth ctx act).map Result.state).getD s

def vacant : State := State.empty config
def keyA : Key := ⟨101, 2, 1001⟩
def keyB : Key := ⟨102, 3, 1002⟩
def keyC : Key := ⟨103, 2, 1003⟩
def first : State := after vacant (atBlock 18 1) (.register keyA 11 1)
def both : State := after first (atBlock 18 2) (.register keyB 27 2)

-- Id/seat zero is present. Rejected registrations consume neither a seat nor an identity.
example : (execute vacant auth (atBlock 18 1) (.register keyA 11 1)).bind Result.registeredId =
    some 0 := by decide +kernel
example : (bondForKey both 101, seatOfBond both 0, bondInSeat both 0) =
    (some 0, some 0, some 0) := by decide +kernel
example : (bondForKey both 103, seatOfBond both 2, bondInSeat both 2) =
    (none, none, none) := by decide +kernel
example : execute vacant auth (atBlock 18 0) (.register keyA 11 0) = none := by decide +kernel
example : execute vacant auth (atBlock 18 1) (.register keyA 9 1) = none := by decide +kernel
example : execute vacant auth (atBlock 18 1) (.register keyA 11 2) = none := by decide +kernel
example : execute vacant rejectTransfers (atBlock 18 1) (.register keyA 11 1) = none :=
  by decide +kernel
example : execute first auth (atBlock 18 2) (.register keyA 11 2) = none := by decide +kernel
example : execute both auth (atBlock 18 3) (.register keyC 11 3) = none := by decide +kernel
example : execute vacant auth (atBlock 18 0) (.requestExit 0) = none := by decide +kernel
example : execute both auth (atBlock noExit 1) (.requestExit 0) = none := by decide +kernel

def start (s : State) (height bitmap : Nat) : State :=
  onBlockStart s height systemCaller 2 bitmap true

def misses (s : State) (seat : Nat) : Option Nat := (liveSeat s seat).map LiveSeat.misses
def balance (s : State) (id : Nat) : Option Nat := (bondAt s id).map Bond.effStake

-- Both seats miss once, then one reset branch and one penalty branch from that same parent.
def firstMiss : State := start both 20 (2^127 + 3)
def restoredSignature : State := start firstMiss 21 2
def penalized : State := start firstMiss 21 3

example : (misses firstMiss 0, misses firstMiss 1, misses firstMiss 127) =
    (some 1, some 1, none) := by decide +kernel
example : (firstMiss.snapshot.height, firstMiss.snapshot.totalStake, firstMiss.generation) =
    (20, 38, 2) := by decide +kernel
example : firstMiss.snapshot.members = [(0, ⟨2, 1001, 3⟩), (1, ⟨3, 1002, 9⟩)] := by decide +kernel
example : (balance restoredSignature 0, misses restoredSignature 0) = (some 11, some 0) :=
  by decide +kernel
example : (balance penalized 0, seatForKey penalized 101,
    (bondAt penalized 0).map Bond.exitHeight) = (some 8, none, some noExit) := by decide +kernel
example : (balance penalized 1, seatForKey penalized 102, misses penalized 1) =
    (some 21, some 1, some 2) := by decide +kernel
example : (blockStartTransition firstMiss 21 systemCaller 2 3 true).map Result.transfers =
    some [.pay 99 3, .pay 99 6] := by decide +kernel
example : penalized.snapshot = { firstMiss.snapshot with height := 21 } := by decide +kernel

-- The same misses at an absolute boundary take effect in that call's full store.
def boundaryPenalty : State := start (start both 127 3) 128 3
example : (boundaryPenalty.snapshot.height, boundaryPenalty.snapshot.totalStake,
    boundaryPenalty.snapshot.seats.length, boundaryPenalty.snapshot.seats[0]?,
    boundaryPenalty.snapshot.seats[127]?) = (128, 21, 128, some none, some none) := by
  decide +kernel
example : boundaryPenalty.snapshot.members = [(1, ⟨3, 1002, 7⟩)] := by decide +kernel
example : onBlockStart firstMiss 21 systemCaller 3 3 false = firstMiss := by decide +kernel
example : onBlockStart firstMiss 21 1 3 3 true = firstMiss := by decide +kernel

def thirdMiss : State := start penalized 22 2
def fourthMiss : State := start thirdMiss 23 2

example : (balance thirdMiss 1, misses thirdMiss 1) = (some 21, some 3) := by decide +kernel
example : (balance fourthMiss 1, misses fourthMiss 1) = (some 16, some 4) := by decide +kernel
example : (balance (start penalized 22 0) 1, misses (start penalized 22 0) 1) =
    (some 21, some 0) := by decide +kernel
example : misses (onBlockStart penalized 22 systemCaller 3 0 false) 1 = some 2 := by decide +kernel

-- Release between stores clears the live seat without taking a payment or changing its record.
def released : State := start fourthMiss 24 2

example : (balance released 1, (bondAt released 1).map Bond.exitHeight,
    seatForKey released 102, misses released 1, released.snapshot.totalStake) =
    (some 16, some noExit, none, none, 38) := by decide +kernel
example : (blockStartTransition fourthMiss 24 systemCaller 2 2 true).map Result.transfers =
    some [] := by decide +kernel
example : (balance (start fourthMiss 24 0) 1, misses (start fourthMiss 24 0) 1) =
    (some 16, some 0) := by decide +kernel

-- At a shared threshold the payment is still due. A positive top-up reseats the eligible
-- bond immediately, but the stored records and total wait for a full store.
def sameLimit : State := { firstMiss with config := { config with missReleaseLimit := 2 } }
def sameLimitReleased : State := start sameLimit 21 2
def releasedTopUp : State := after released (atBlock 24 2) (.topUp 1 1)

example : (blockStartTransition sameLimit 21 systemCaller 2 2 true).map Result.transfers =
    some [.pay 99 6] := by decide +kernel
example : (balance sameLimitReleased 1, seatForKey sameLimitReleased 102,
    sameLimitReleased.snapshot.members) = (some 21, none, firstMiss.snapshot.members) := by
  decide +kernel
example : (balance releasedTopUp 1, seatForKey releasedTopUp 102, misses releasedTopUp 0,
    releasedTopUp.snapshot.totalStake, (start releasedTopUp 25 0).snapshot.totalStake,
    (start releasedTopUp 128 0).snapshot.totalStake) =
    (some 17, some 0, some 0, 38, 38, 17) := by decide +kernel

-- Topping up an occupied seat keeps its miss count. A seatless bond readmits only at the
-- minimum and needs a vacancy in that same call. The new occupant starts at zero misses.
def occupiedTopUp : State := after firstMiss (atBlock 20 2) (.topUp 1 3)
def shortTopUp : State := after penalized (atBlock 21 1) (.topUp 0 1)
def reseated : State := after shortTopUp (atBlock 21 1) (.topUp 0 1)
def filled : State := after penalized (atBlock 21 3) (.register keyC 11 3)

example : (balance occupiedTopUp 1, misses occupiedTopUp 1) = (some 30, some 1) := by decide +kernel
example : occupiedTopUp.snapshot = firstMiss.snapshot := by decide +kernel
example : (balance shortTopUp 0, seatForKey shortTopUp 101) = (some 9, none) := by decide +kernel
example : (seatForKey reseated 101, bondInSeat reseated 0, misses reseated 0) =
    (some 0, some 0, some 0) := by decide +kernel
example : reseated.snapshot = penalized.snapshot := by decide +kernel
example : (start reseated 128 0).snapshot.members =
    [(0, ⟨2, 1001, 3⟩), (1, ⟨3, 1002, 7⟩)] := by decide +kernel
example : (bondForKey filled 103, seatForKey filled 103, misses filled 0) =
    (some 2, some 0, some 0) := by decide +kernel
example : execute filled auth (atBlock 21 1) (.topUp 0 2) = none := by decide +kernel
example : execute penalized auth (atBlock 21 2) (.topUp 0 2) = none := by decide +kernel
example : execute penalized auth (atBlock 21 1) (.topUp 0 limit256) = none := by decide +kernel

-- Exit releases a live seat immediately. Its stale snapshot survives the block's calls.
-- Positive principal requires the owner after the full delay, and the key remains reserved.
def exited : State := after penalized (atBlock 21 2) (.requestExit 1)
def withdrawn : State := after exited (atBlock 26 2) (.withdraw 1 4)

example : (seatOfBond exited 1, bondInSeat exited 1, exited.snapshot) =
    (none, none, penalized.snapshot) := by decide +kernel
example : ((start exited 22 2).snapshot.members, misses (start exited 22 2) 1,
    (start exited 128 0).snapshot.members) = (firstMiss.snapshot.members, none, []) := by
  decide +kernel
example : execute exited auth (atBlock 22 2) (.topUp 1 1) = none := by decide +kernel
example : execute exited auth (atBlock 25 2) (.withdraw 1 4) = none := by decide +kernel
example : execute exited auth (atBlock 26 4) (.withdraw 1 4) = none := by decide +kernel
example : (execute exited auth (atBlock 26 2) (.withdraw 1 4)).map Result.transfers =
    some [.pay 4 21] := by decide +kernel
example : bondAt withdrawn 1 = some {
    key := keyB, owner := 0, effStake := 0, exitHeight := 21 } :=
  by decide +kernel
example : bondForKey withdrawn 102 = some 1 := by decide +kernel
example : execute withdrawn auth (atBlock 26 2) (.register keyB 11 2) = none := by decide +kernel

-- The boundary call and the first retry fail. The store at 130 copies the latest live
-- seats. The next boundary stays at 256 even if another call fails in between.
def failed128 : State := onBlockStart released 128 systemCaller 2 0 false
def failed129 : State := onBlockStart failed128 129 systemCaller 2 0 false
def retried : State := start (after failed129 (atBlock 129 2) (.topUp 1 1)) 130 0
def resumed : State := start (onBlockStart retried 140 systemCaller 2 0 false) 141 0

example : (failed129.snapshot.height, retried.snapshot.height, retried.snapshot.totalStake,
    retried.snapshot.lastFullStoreHeight) = (24, 130, 17, 130) := by decide +kernel
example : (resumed.snapshot.height, resumed.snapshot.lastFullStoreHeight,
    (start resumed 255 0).snapshot.lastFullStoreHeight,
    (start resumed 256 0).snapshot.lastFullStoreHeight) = (141, 130, 130, 256) := by decide +kernel

-- Recovery refreshes the store on its first success, including at 127 just before 128.
def recovered : State := onBlockStart firstMiss 127 systemCaller 3 0 true
def failedRecovery : State := onBlockStart boundaryPenalty 140 systemCaller 3 0 false
example : (recovered.snapshot.lastFullStoreHeight,
    (onBlockStart recovered 128 systemCaller 3 0 true).snapshot.lastFullStoreHeight,
    failedRecovery.generation,
    (onBlockStart failedRecovery 141 systemCaller 3 0 true).snapshot.lastFullStoreHeight) =
    (127, 128, 2, 141) := by decide +kernel

-- Evidence may be historical. The part-set header is part of the signed block identity.
def voteA : Vote := ⟨2, 18, 1, ⟨some 71, 2, some 72⟩, -1, 10⟩
def voteB : Vote := { voteA with blockId := ⟨some 71, 3, some 72⟩ }
def slashed : State := after firstMiss (atBlock 20 1) (.slashDoubleSign 1 voteA voteB 101 101)

-- The protobuf nil vote omits both hashes. Each present zero word is a different identity.
def nilVote : Vote := { voteA with blockId := ⟨none, 0, none⟩ }

example : doubleSign firstMiss auth 1 nilVote { nilVote with blockId := ⟨some 0, 0, none⟩ }
    101 101 = some 0 := by decide +kernel
example : doubleSign firstMiss auth 1 nilVote { nilVote with blockId := ⟨none, 0, some 0⟩ }
    101 101 = some 0 := by decide +kernel
example : doubleSign firstMiss auth 1 nilVote { nilVote with blockId := ⟨some 0, 0, some 0⟩ }
    101 101 = some 0 := by decide +kernel
example : doubleSign firstMiss auth 1 nilVote nilVote 101 101 = none := by decide +kernel

-- The first and the last height and round that evidence can have, and their neighbors.
private def votesAt (height round : Nat) : Option Nat :=
  doubleSign firstMiss auth 1 { voteA with height, round } { voteB with height, round } 101 101
example : votesAt 1 0 = some 0 ∧ votesAt (2^63 - 1) (2^31 - 1) = some 0 ∧ votesAt 0 0 = none ∧
    votesAt (2^63) 0 = none ∧ votesAt 1 (2^31) = none := by decide +kernel

-- Before the first block start only evidence of generation 0 counts.
example : doubleSign both auth 0 voteA voteB 101 101 = some 0 ∧
    doubleSign both auth 1 voteA voteB 101 101 = none := by decide +kernel

example : execute firstMiss auth (atBlock 20 1) (.slashDoubleSign 1 voteA voteB 101 102) =
    none := by decide +kernel
example : execute firstMiss auth (atBlock 20 1) (.slashDoubleSign 1 voteA voteB 103 103) =
    none := by decide +kernel
example :
    let target := after firstMiss (atBlock 20 1) (.slashDoubleSign 1 voteA voteB 102 102)
    (balance target 0, balance target 1) = (some 11, some 0) := by decide +kernel
example : doubleSign firstMiss auth 3 voteA voteB 101 101 = none := by decide +kernel
example : doubleSign { firstMiss with generation := limit48 } auth limit48 voteA voteB 101 101 =
    none := by decide +kernel
example : doubleSign firstMiss auth 1 voteA { voteA with timestampSeconds := 0 } 101 101 =
    none := by decide +kernel
example :
    let inDomain := { auth with recoverVote := fun gen _ sig ↦ if gen = 1 then some sig else none }
    doubleSign firstMiss inDomain 1 voteA voteB 101 101 = some 0 ∧
    doubleSign firstMiss inDomain 2 voteA voteB 101 101 = none := by decide +kernel
example : (execute firstMiss auth (atBlock 20 1) (.slashDoubleSign 1 voteA voteB 101 101)).map
    Result.transfers = some [.pay 1 2, .pay 99 9] := by decide +kernel
example : (balance slashed 0, seatOfBond slashed 0, slashed.snapshot) =
    (some 0, none, firstMiss.snapshot) := by decide +kernel
example : (execute slashed auth (atBlock 25 7) (.withdraw 0 4)).map Result.transfers = some [] :=
  by decide +kernel

-- The DAO acts on the balance at execution, including a top-up, and keeps an earlier exit.
def topped : State := after firstMiss (atBlock 20 2) (.topUp 1 4)
def earlierExit : State := after topped (atBlock 21 2) (.requestExit 1)
def forfeiture : Action := .forfeit 1 200 124
def forfeited : State := after earlierExit (atBlock 24 9) forfeiture

example : execute earlierExit auth (atBlock 24 2) forfeiture = none := by decide +kernel
example : execute earlierExit auth (atBlock 25 9) forfeiture = none := by decide +kernel
example : execute earlierExit rejectTransfers (atBlock 24 9) forfeiture = none := by decide +kernel
example : execute earlierExit auth { (atBlock 24 9) with entered := true } forfeiture = none :=
  by decide +kernel
example : (execute earlierExit auth (atBlock 24 9) forfeiture).map
    (fun r ↦ (r.forfeiture, r.transfers)) =
    some (some ⟨1, 200, 31, 8⟩, [.pay 99 8]) := by decide +kernel
example : (balance forfeited 1, (bondAt forfeited 1).map Bond.exitHeight, forfeited.snapshot) =
    (some 23, some 21, firstMiss.snapshot) := by decide +kernel
example : execute forfeited auth (atBlock 24 9) (.forfeit 1 201 124) = none := by decide +kernel
example : (execute forfeited auth (atBlock 24 9) (.forfeit 0 200 124)).isSome = true :=
  by decide +kernel
example : balance (after forfeited (atBlock 25 7) (.slashDoubleSign 1 voteA voteB 102 102)) 1 =
    some 0 := by decide +kernel
-- A later slash keeps the earlier exit: the exit only moves earlier.
example : (bondAt (after forfeited (atBlock 25 7) (.slashDoubleSign 1 voteA voteB 102 102)) 1).map
    Bond.exitHeight = some 21 := by decide +kernel
example : ((bondAt (after forfeited (atBlock 26 2) (.withdraw 1 4)) 1).map Bond.forfeited) =
    some true := by decide +kernel

-- One run of calls through `runCalls`: two registrations, misses until seat 1 is released, then
-- a top-up that seats bond 1 again, in the vacant seat 0, with no misses. It matches the
-- step-by-step states above.
def cycle : List (Nat × Call) :=
  [(18, .transaction 118 1 (.register keyA 11 1)), (18, .transaction 118 2 (.register keyB 27 2)),
   (20, .blockStart 2 (2^127 + 3) true), (21, .blockStart 2 3 true), (22, .blockStart 2 2 true),
   (23, .blockStart 2 2 true), (24, .blockStart 2 2 true), (24, .transaction 124 2 (.topUp 1 1))]
def cycled : State := runCalls auth vacant cycle

example : runCalls auth vacant (cycle.take 7) = released := by decide +kernel
example : cycled = releasedTopUp := by decide +kernel
example : (seatOfBond cycled 1, misses cycled 0, misses cycled 1) = (some 0, some 0, none) :=
  by decide +kernel

-- Block 21 records the second miss of both bonds. It takes 3 of bond 0's 11 and pays both
-- penalties to `slashSink`.
example : PrincipalLoss auth (runCalls auth vacant (cycle.take 3)) 0
    { owner := 1, key := keyA, effStake := 11, seat := some 0 } (21, .blockStart 2 3 true) 8
    [.pay 99 3, .pay 99 6] := by
  have paid : (callResult auth (runCalls auth vacant (cycle.take 3))
      (21, .blockStart 2 3 true)).transfers = [.pay 99 3, .pay 99 6] := by decide +kernel
  rw [← paid]
  exact principal_loss_has_cause ⟨config, cycle.take 3, rfl⟩ _
    (new := { owner := 1, key := keyA, effStake := 8 }) (by decide +kernel) (by decide +kernel)
    (by decide)

-- Every token taken in is paid out or held as principal: 39 in, penalties 9 and 5 out, and 8
-- plus 17 held. After bond 0 exits and withdraws, its 8 leave and it holds nothing.
def drained : List (Nat × Call) :=
  cycle ++ [(24, .transaction 124 1 (.requestExit 0)), (29, .transaction 129 1 (.withdraw 0 1))]

example : (paidIn (runTransfers auth vacant cycle), paidOut (runTransfers auth vacant cycle),
    principal cycled) = (39, 14, 25) := by decide +kernel
example : (paidIn (runTransfers auth vacant drained), paidOut (runTransfers auth vacant drained),
    principal (runCalls auth vacant drained), balance (runCalls auth vacant drained) 0,
    (bondAt (runCalls auth vacant drained) 0).map Bond.withdrawn) =
    (39, 22, 17, some 0, some true) := by decide +kernel

-- A forfeited bond has an exit, so a top-up is rejected and no block start seats it again.
def forfeitTrace : List (Nat × Call) :=
  [(18, .transaction 118 1 (.register keyA 11 1)), (18, .transaction 118 2 (.register keyB 27 2)),
   (19, .transaction 119 9 (.forfeit 1 200 124)), (19, .transaction 119 2 (.topUp 1 5)),
   (20, .blockStart 2 0 true)]
def forfeitRun : State := runCalls auth vacant forfeitTrace

example : execute (runCalls auth vacant (forfeitTrace.take 3)) auth (atBlock 19 2) (.topUp 1 5) =
    none := by decide +kernel
example : ((bondAt forfeitRun 1).map Bond.forfeited, (bondAt forfeitRun 1).map Bond.exitHeight,
    balance forfeitRun 1, seatOfBond forfeitRun 1, forfeitRun.snapshot.members) =
    (some true, some 19, some 20, none, [(0, ⟨2, 1001, 3⟩)]) := by decide +kernel

-- At height 2^48 - 1 a forfeiture sets no exit on a bond that has none, because it keeps the lower
-- of the old exit and the height. A top-up in that block then seats the forfeited bond again.
def lateForfeit : List (Nat × Call) :=
  [(18, .transaction 118 1 (.register keyA 11 1)), (18, .transaction 118 2 (.register keyB 27 2)),
   (noExit, .transaction 119 9 (.forfeit 1 200 124)), (noExit, .transaction 119 2 (.topUp 1 5))]
def lateRun : State := runCalls auth vacant lateForfeit

example : ((bondAt lateRun 1).map Bond.forfeited, (bondAt lateRun 1).map Bond.exitHeight,
    seatOfBond lateRun 1) = (some true, some noExit, some 1) := by decide +kernel

-- A power wider than its 64-bit field fails the block start. One unit less fits.
def wide (amount : Nat) : State := after vacant (atBlock 18 1) (.register keyA amount 1)

example : blockStartTransition (wide (3 * 2^64)) 20 systemCaller 2 0 true = none := by
  decide +kernel
example : onBlockStart (wide (3 * 2^64)) 20 systemCaller 2 0 true = wide (3 * 2^64) := by
  decide +kernel
example : (blockStartTransition (wide (3 * 2^64 - 1)) 20 systemCaller 2 0 true).map
    (fun result ↦ result.state.snapshot.members) = some [(0, ⟨2, 1001, 2^64 - 1⟩)] := by
  decide +kernel

-- STAKE-4.1-40a. The configured minimum is the initial value on both deployment paths.
example :
    let bad := { deployment with minStake := deployment.vpUnit - 1 }
    initializeStaking bad true = none ∧ initializeStaking bad false = none ∧
    initializeStaking { deployment with minStake := limit256 } false = none ∧
    initializeStaking deployment true = some { state := State.empty deployment } ∧
    initializeStaking deployment false = some {
      state := State.empty deployment
      minStakeEvents := [.minStakeUpdated (10^24)] } := by decide +kernel

private def update (s : State) (v : Nat) : State :=
  after s (atBlock 20 config.dao) (.setMinStake v)

example :
    execute firstMiss auth (atBlock 20 1) (.setMinStake 12) = none ∧
    execute firstMiss auth (atBlock 20 config.dao) (.setMinStake (config.vpUnit - 1)) = none ∧
    execute firstMiss auth (atBlock 20 config.dao) (.setMinStake limit256) = none ∧
    execute firstMiss auth { atBlock 20 config.dao with entered := true } (.setMinStake 12) = none ∧
    (start (after (update vacant 3) (atBlock 20 1) (.register keyA 3 1)) 21 0).snapshot.members =
      [(0, ⟨2, 1001, 1⟩)] := by decide +kernel

private def raised := update firstMiss 27
private def lowered := update raised 10

example : raised.minStake = 27 ∧ seatForKey raised 101 = none ∧
    (bondAt raised 0).map Bond.exitHeight = some noExit ∧ balance raised 0 = some 11 ∧
    misses raised 0 = none ∧ misses raised 1 = some 1 ∧
    raised.snapshot = firstMiss.snapshot ∧ (start raised 127 0).snapshot.totalStake = 38 ∧
    (start raised 128 0).snapshot.members = [(1, ⟨3, 1002, 9⟩)] := by decide +kernel

-- The live value governs later transactions in the same block and the next penalty.
example :
    execute raised auth (atBlock 20 3) (.register keyC 26 3) = none ∧
    seatOfBond (after raised (atBlock 20 3) (.register keyC 27 3)) 2 = some 0 ∧
    (balance (start raised 21 2) 1, seatOfBond (start raised 21 2) 1) = (some 21, none) ∧
    (balance (start lowered 21 2) 1, seatOfBond (start lowered 21 2) 1) = (some 21, some 1) ∧
    seatOfBond lowered 0 = none ∧
    misses (after lowered (atBlock 20 1) (.topUp 0 1)) 0 = some 0 := by decide +kernel

example :
    let full := after lowered (atBlock 20 3) (.register keyC 10 3)
    let blocked := update firstMiss (limit256 - 1)
    let paid := after blocked (atBlock 20 1) (.topUp 0 1)
    execute full auth (atBlock 20 1) (.topUp 0 1) = none ∧
    execute blocked auth (atBlock 20 3) (.register keyC 27 3) = none ∧
    (balance paid 0, seatOfBond paid 0) = (some 12, none) := by decide +kernel

-- RECOV-8-59.k,l. The old generation executes the raise at c+1. Restart from c = 20.
example :
    let discarded := runCalls auth firstMiss
      [(21, .blockStart 2 0 true), (21, .transaction 121 config.dao (.setMinStake 27))]
    let restart := onBlockStart firstMiss 21 systemCaller 3 0 true
    let replayed := after restart (atBlock 21 config.dao) (.setMinStake 27)
    let kept := onBlockStart raised 21 systemCaller 3 0 true
    (discarded.minStake, seatOfBond discarded 0) = (27, none) ∧
    (restart.minStake, seatOfBond restart 0, misses restart 0) = (10, some 0, some 0) ∧
    (bondAt replayed 0).map Bond.exitHeight = some noExit ∧
    replayed.snapshot = restart.snapshot ∧
    (seatOfBond replayed 0, balance replayed 0, replayed.snapshot.totalStake) =
      (none, some 11, 38) ∧
    (kept.minStake, seatOfBond kept 0, kept.snapshot.totalStake) = (27, none, 27) := by
  decide +kernel

example :
    let calls := [27, 10].map fun v ↦ (20, Call.transaction 120 config.dao (.setMinStake v))
    let inOrder := runCalls auth firstMiss calls
    let reversed := runCalls auth firstMiss calls.reverse
    inOrder.minStake = 10 ∧ reversed.minStake = 27 ∧
    seatOfBond inOrder 0 = none ∧ seatOfBond reversed 0 = none := by decide +kernel

-- STAKE-4.1-40a.g. All 128 seats are occupied, with bond ids in reverse seat order.
private def allSeats : State :=
  let indices := List.range 128
  { config := { deployment with nMax := 128 }
    bonds := (indices.map fun id ↦
      { owner := id + 1, key := ⟨id + 1, 2, id + 1⟩, effStake := 10^24, seat := some (127 - id) }
    ).toArray
    seats := (indices.map fun seat ↦ some ⟨127 - seat, 1⟩).toArray }

example :
    let changed := execute allSeats auth (atBlock 20 config.dao) (.setMinStake (limit256 - 1))
    changed.map Result.minStakeEvents = some (.minStakeUpdated (limit256 - 1) ::
      (List.range 128).map fun seat ↦ .seatReleased (127 - seat) seat) ∧
    changed.map (fun r ↦ r.state.seats) = some (Array.replicate 128 none) := by decide +kernel

private def gated := State.empty { config with registrar := 8 }
private def permit : Action := .setKeyAllowed keyA.ckAddr true
private def allowed := after gated (atBlock 18 8) permit
private def seated := start (after allowed (atBlock 18 1) (.register keyA 11 1)) 19 0
private def revoked := after seated (atBlock 19 8) (.setKeyAllowed keyA.ckAddr false)

example :
    execute gated auth (atBlock 18 config.dao) permit = none ∧
    execute vacant auth (atBlock 18 0) permit = none ∧
    keyAllowed first keyA.ckAddr = false ∧ seatForKey first keyA.ckAddr = some 0 ∧
    execute gated auth (atBlock 18 1) (.register keyA 11 1) = none ∧
    keyAllowed allowed keyA.ckAddr = true ∧
    (execute allowed auth (atBlock 18 8) permit).bind Result.keyAllowedSet = some (101, true) ∧
    execute allowed auth (atBlock 18 2) (.register keyB 11 2) = none := by decide +kernel

example :
    (execute seated auth (atBlock 19 8) (.setKeyAllowed 101 false)).bind Result.keyAllowedSet =
      some (101, false) ∧
    keyAllowed revoked 101 = false ∧ seatForKey revoked 101 = some 0 ∧
    (bondAt revoked 0).map Bond.exitHeight = some noExit ∧ revoked.snapshot = seated.snapshot ∧
    balance (after revoked (atBlock 19 1) (.topUp 0 1)) 0 = some 12 := by decide +kernel

-- A top-up below the new minimum succeeds. The one that would take a seat needs permission.
example :
    let unseated := update revoked 13
    let below := after unseated (atBlock 20 1) (.topUp 0 1)
    let restored := after below (atBlock 20 8) permit
    (balance below 0, seatOfBond below 0) = (some 12, none) ∧
    execute below auth (atBlock 20 1) (.topUp 0 1) = none ∧
    seatOfBond restored 0 = none ∧
    seatOfBond (after restored (atBlock 20 1) (.topUp 0 1)) 0 = some 0 := by decide +kernel

-- STAKE-4.1-40b.h. The miss release leaves enough stake to retake the seat.
example :
    let topped := after revoked (atBlock 19 1) (.topUp 0 10)
    let missed := [20, 21, 22, 23, 24].foldl (fun s h ↦ start s h 1) topped
    let restored := after missed (atBlock 24 8) permit
    (balance missed 0, seatOfBond missed 0) = (some 12, none) ∧
    execute missed auth (atBlock 24 1) (.topUp 0 1) = none ∧
    seatOfBond restored 0 = none ∧
    seatOfBond (after restored (atBlock 24 1) (.topUp 0 1)) 0 = some 0 := by decide +kernel

example :
    let paused := { allowed with config := config }
    let replaced := { paused with config := { config with registrar := 7 } }
    execute paused auth (atBlock 18 8) (.setKeyAllowed 101 false) = none ∧
    seatOfBond (after paused (atBlock 18 2) (.register keyB 11 2)) 0 = some 0 ∧
    keyAllowed paused 101 = true ∧ keyAllowed replaced 101 = true ∧
    execute replaced auth (atBlock 18 8) (.setKeyAllowed 101 false) = none ∧
    keyAllowed (after replaced (atBlock 18 7) (.setKeyAllowed 101 false)) 101 = false ∧
    seatOfBond (after replaced (atBlock 18 1) (.register keyA 11 1)) 0 = some 0 := by decide +kernel

end Etna.Design.L2Staking.Tests
